#!/usr/bin/env bash
# vmsync benchmark / integration harness.
#
# Drives a real `vmsync` binary against a real source/target VM pair over
# the full combination of transport settings (bridge on/off, -use-ssh,
# -compress algo/level, -netbuffer), plus full sync, incremental sync,
# -reinit, -reinit-after-failures, all three -verify modes with deliberate
# target-side disk tampering to confirm mismatch detection actually works,
# and the external-snapshot lifecycle (sync while a source-side external
# snapshot exists, then again after it's removed) -- reporting a
# wall-clock sync time (and, where the textfile has it, bytes transferred)
# for every run.
#
# SAFETY: this is a genuinely destructive tool. It repeatedly -reinit's the
# target replica (deletes and recreates it from scratch), and deliberately
# corrupts the target's disk file to test verify detection (always healed
# with a full -reinit resync immediately after, but a script bug or an
# interrupted run could leave the target replica in a bad state). Point
# this at a disposable test VM, never a real, in-use replication pair. See
# README.md before running this anywhere near production.
#
# Usage:
#   cp bench.conf.example bench.conf   # then edit it
#   ./bench.sh --dry-run               # print every command, touch nothing
#   ./bench.sh                         # run for real (needs bench.conf's
#                                       # I_UNDERSTAND_THIS_IS_DESTRUCTIVE=yes)
#
# See ./bench.sh --help for all options.

set -euo pipefail

# Every verdict in this harness is read out of a tool's output, so the tools
# must speak one language. LC_ALL, not LANG: LANG is only the fallback and
# loses to an LC_MESSAGES or LC_ALL already in the operator's environment,
# which is exactly the case this guards against.
#
# virsh is the obvious one -- it translates its own labels and values through
# gettext, so `domstate` answers in French and `dominfo` prints a localized
# "Persistent" label (in our case "Persist-a-nt"), and every exact-string comparison here
# assumes the English vocabulary. virsh_uri has always forced this for itself;
# this covers everything else: qemu-img, stat, ls, date and df are parsed too,
# and under a French locale `ls` prints "4,0K" and "6 oct." while a decimal
# comma turns a size comparison into a string nobody can parse. It also pins
# sort collation, so an ordering assertion means the same thing on every host.
#
# Exported, so it reaches every local child process. The remote side is a fresh
# login shell that reads the TARGET host's own profile, so ssh_host_cmd exports
# it again at the far end -- see lib/common.sh.
export LC_ALL=C LANG=C

# grep_q PATTERN... -- `grep -q` that cannot report a match as a non-match.
#
# `cmd | grep -q X` is a trap under the `set -o pipefail` above. grep -q exits
# the instant it matches; cmd is then killed by SIGPIPE on its next write, and
# pipefail makes the pipeline's status that of the rightmost non-zero member --
# 141. A MATCH is reported as "no match", and the caller reads it as absence.
#
# What makes it dangerous is that it is data-dependent. When cmd has already
# finished writing (output short enough to fit the pipe buffer, or the match on
# its LAST line) nothing is left to write, no SIGPIPE arrives, and the status is
# a correct 0. So the check works perfectly until the output grows, and the day
# it breaks is the day a second record appears.
#
# Measured here on 2026-11-03, against a domain with two checkpoints: cp_listed
# returned 141 for a checkpoint that was present but listed FIRST, and 0 for the
# one listed LAST. Stage 23 therefore stood down reporting that libvirt had
# refused to create a checkpoint whose own output said "created" -- the plant
# had worked, and the verdict named the wrong culprit.
#
# Distinct from the hazard bench.sh:9182 describes, which is the left-hand
# command exiting non-zero of its own accord, after writing everything. Same
# symptom, opposite cause: there the writer fails on its own, here the reader
# kills it. Both are cured by not asking the pipeline for the answer.
#
# Reading to EOF is the whole cure, so this drops -q and discards the matches
# instead. Keep using it rather than `grep -q` for anything whose left-hand
# side is a command: a bare `grep -q` reads as correct and is the thing that
# hid this for as long as it did.
grep_q() {
	grep "$@" >/dev/null
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

# XTRACE ON STDERR CANNOT BE USED HERE, and it has to be refused rather than
# tolerated.
#
# This harness folds a virsh command's stderr into its stdout on purpose, so
# that a failure's own text reaches the caller instead of arriving as a bare
# "cannot query state" -- see dom_state in lib/common.sh. xtrace also writes to
# stderr, and inside those command substitutions the two meet: the trace lines
# land in the captured VALUE. dom_state then returns a transcript of itself
# rather than "shut off", and the preflight dies reporting
#
#   target domain 'x' is '+++localuri=...domstate...shutoff', expected 'shut off'
#
# which sends whoever reads it to the hypervisor to look at a domain that was
# fine. Every function following that documented pattern has the same problem,
# so there is nothing to fix locally -- only a way to trace that does not route
# through fd 2.
# MOVED, not refused. `bash -x ./bench.sh` is the reflex, and a harness that
# answers it by telling the operator to re-run it differently has made them do
# a two-step dance for an answer it could simply have given. The trace is still
# produced in full -- it goes to a file, named below, which also stops it
# interleaving with the report.
#
# Only when it is on stderr: an operator who has already pointed
# BASH_XTRACEFD somewhere has solved this themselves and is left alone.
case $- in
*x*)
	if [ -z "${BASH_XTRACEFD:-}" ] || [ "${BASH_XTRACEFD:-}" = 2 ]; then
		bench_xtrace_file="${TMPDIR:-/tmp}/vmsync-bench-xtrace.$$"
		if exec 9>"$bench_xtrace_file"; then
			BASH_XTRACEFD=9
			export BASH_XTRACEFD
			warn "xtrace was going to stderr, where this harness cannot survive it -- virsh's stderr is folded into captured output on purpose (see dom_state), so the trace would be read back as a domain's state and the run would refuse against a healthy fixture. The trace is now going to $bench_xtrace_file instead; everything else is unaffected."
		else
			die "xtrace is on and going to stderr, which this harness cannot survive: it folds virsh's stderr into captured output deliberately (see dom_state), so the trace would be read back as a domain's state and the run would refuse against a healthy fixture. The trace could not be redirected to $bench_xtrace_file either -- point it somewhere writable yourself:
    exec 9>/some/writable/path; BASH_XTRACEFD=9 bash -x $0 $*"
		fi
	fi
	;;
esac

CONF="$SCRIPT_DIR/bench.conf"
SCENARIOS="$SCRIPT_DIR/scenarios.conf"
DRY_RUN=no
ONLY_PATTERN=""
STAGES="matrix,verify,reinit,snapshot,journal,retention"

# ALL_STAGES -- every stage, in stage-number order, which is also the order a
# full run executes them in.
#
# Defined once and used by three things that were drifting apart: the `all` and
# `all-but-matrix` keywords below, the "want ..." list the unknown-stage
# refusal prints, and --help. A stage added to the dispatcher but not to one of
# those is invisible in exactly the way that costs an afternoon.
# Genuinely 1..26, verified against stage_number rather than taken on trust.
# The "want ..." list this was first copied from had checksum third, for
# historical reasons, which made `--stages all` run stage 13 before stage 3
# while --help promised stage-number order.
ALL_STAGES="matrix,verify,reinit,snapshot,define,failover,fence-agent,verify-long,retention,restore,invert,wedge,checksum,verify-failure,commit-barrier,interrupted-reinit,journal,colocated,leftovers,reinit-order,lock-lease,redefine-probe,reinit-orphan,supervise,exclude,generation,qmp-census,ignore-disk,no-helper,source-job,relay-keepalive,frozen-start,stop-signal"

# INTERRUPTED: vmsync catches SIGINT/SIGTERM itself (cleanup, then a plain
# os.Exit(1) -- see cmd/vmsync/main.go's own signal handling), so a Ctrl+C
# that lands while a vmsync child is running exits *normally* as far as
# bash is concerned; the usual "child died from an uncaught signal"
# propagation never fires, and this script would otherwise just log that
# one combination as failed and move on to the next of however many
# hundred are queued. Trapping the signal here and checking the flag right
# after every run_vmsync call (its one common chokepoint) makes Ctrl+C
# actually stop the whole harness -- after finishing the report for
# whatever already ran, not silently mid-write.
INTERRUPTED=no
trap 'INTERRUPTED=yes' INT TERM

# bench_ident -- what this harness is, as a content hash of itself.
#
# WHY A HASH AND NOT A VERSION NUMBER. There is nothing here to bump: this is
# one script, edited in the tree and copied to wherever it runs, and the copy on
# a bench host is routinely ahead of or behind the tree it came from with
# nothing recording which. A number needs somebody to remember; a hash is true
# by construction. It also resolves to an exact commit, because every
# historical blob of this file is distinct:
#
#   git log --format=%H -- contrib/bench/bench.sh | while read h; do
#     printf '%s %s\n' "$(git show "$h:contrib/bench/bench.sh" | sha256sum | cut -d' ' -f1)" "$h"; done
#
# and a hash matching NOTHING in that list is itself the answer -- the deployed
# copy was edited in place.
#
# NOT `git describe`. The tree is not always beside the script, and the thing
# that produced a results set is frequently not a commit at all: the run in
# results/20260921-141557 matches no revision that existed when it ran, and the
# only revision emitting its report shape is six days later. A hash says what
# ran. A revision says what somebody meant to run.
#
# WHY THIS EXISTS AT ALL. The harness already refuses to trust a stale engine:
# preflight warns that a skewed target binary makes "the report read as an
# engine regression", and warns on mere uncertainty -- "cannot tell whether the
# failover stages are testing the build you just made". The same argument
# applies one level up and was the one version nothing recorded. A stale
# harness is not a quieter version of the same report: commit 782a7b8 replaced
# stage 4e's assertion with its opposite, so a deployed copy from before it
# reports stage 4 FAIL on a healthy host.
#
# sha256sum first, because that is what the matching procedure above uses;
# md5sum as the fallback because preflight already requires it. The algorithm
# is named in the value so two of these can never be compared to each other by
# mistake.
bench_ident() {
	local self="${BASH_SOURCE[0]}"
	if [ ! -r "$self" ]; then
		printf 'unknown (bench.sh is not readable at %s)' "$self"
		return 0
	fi
	if command -v sha256sum >/dev/null 2>&1; then
		printf 'sha256:%s (%s lines)' \
			"$(sha256sum "$self" | cut -d' ' -f1)" "$(wc -l < "$self" | tr -d ' ')"
	elif command -v md5sum >/dev/null 2>&1; then
		printf 'md5:%s (%s lines)' \
			"$(md5sum "$self" | cut -d' ' -f1)" "$(wc -l < "$self" | tr -d ' ')"
	else
		printf 'unknown (neither sha256sum nor md5sum is available)'
	fi
}

usage() {
        cat <<'EOF'
Usage: bench.sh [options]

Options:
      --version           print this harness's content hash and exit. The one
                           question a deployed copy could not previously be
                           asked: which bench.sh is this?
  -c, --config FILE       config file (default: ./bench.conf)
  -s, --scenarios FILE    transport matrix file (default: ./scenarios.conf)
  --only PATTERN          only run Stage 1 scenarios whose name matches
                           PATTERN (a bash glob, e.g. "compress-zstd-*")
  --stages LIST           comma-separated subset of, in stage-number order:
                             1  matrix       13  checksum
                             2  verify       14  verify-failure
                             3  reinit       15  commit-barrier
                             4  snapshot     16  interrupted-reinit
                             5  define       17  journal
                             6  failover     18  colocated
                             7  fence-agent  19  leftovers
                             8  verify-long  20  reinit-order
                             9  retention    21  lock-lease
                            10  restore      22  redefine-probe
                            11  invert       23  reinit-orphan
                            12  wedge       24  supervise
                                                     25  exclude
                                                     26  generation
                                                     27  qmp-census
                                                     28  ignore-disk
                                                     29  no-helper
                                                     30  source-job
                                                     31  relay-keepalive
                                                     32  frozen-start
                                                     33  stop-signal
                           Or one of two shorthands, used on their own rather
                           than inside a list:
                             all             every stage above, in that order
                             all-but-matrix  the same without stage 1, which
                                             is 532 runs and most of an hour
                                             and measures throughput rather
                                             than asserting correctness
                           Runs in whichever order LIST gives them, not a
                           fixed canonical one.
                           (default: matrix,verify,reinit,snapshot,journal,
                           retention; retention is last because it
                           reinitialises the target, and it skips cleanly
                           where the target filesystem cannot reflink. define,
                           failover, fence-agent, verify-long, restore,
                           invert, wedge, checksum, verify-failure,
                           commit-barrier, interrupted-reinit, colocated,
                           leftovers, reinit-order, lock-lease,
                           redefine-probe, reinit-orphan, supervise, exclude,
                           generation, no-helper, source-job,
                           relay-keepalive, frozen-start and stop-signal
                           are opt-in, see below.
                           commit-barrier additionally
                           needs a source domain with two or more qcow2 disks,
                           and skips cleanly without one. colocated needs
                           TARGET_DISK_PATH set and a target filesystem that
                           can reflink, and skips cleanly without either.
                           relay-keepalive needs the source reached over
                           ssh, by SOURCE_SSH_URI or by SOURCE_URI itself,
                           and skips cleanly otherwise)
  --dry-run               print every vmsync command line; touch nothing
                           (no ssh/qemu-io/vmsync calls actually made)
  -h, --help              this text

Stages 2, 3, 4, 9, 10, 11, 13, 14 and 16 each start with their own baseline
full sync, so none of them actually require Stage 1 (or any prior sync) to have
run first -- each is safe to run standalone via --stages. Stage 17 needs no
baseline at all: its one sync is whatever the pair's state makes it, full or
incremental, and either answers what it asks. Stage 4 additionally
requires the SOURCE domain to be running. (Stage 14's baseline is -force-clean
rather than -reinit, because a re-run after a previous attempt left a
verification failure recorded would otherwise be refused by the very interlock
it tests.)

Stage 5 (define) is NOT included by default -- pass --stages ...,define
explicitly. 5a leaves a throwaway domain on the target briefly to force a
UUID collision; 5b runs one sync with vmsync's own -test=failure-define,
making the target redefine fail so the rollback to the previous definition
can be checked; 5c then checks that the same rollback left vmsync's OWN
metadata intact, which 5b's comparison deliberately excludes (vmsync rewrites
that metadata mid-run, so comparing it raw made 5b a false failure) -- a
restored definition whose checkpoint and replica_source were wiped is a
replica the next sync cannot continue and a promotion cannot describe. All
three are no more destructive to the target VM than -reinit already is, and
none touches host-level networking, but they are deliberate failure injection
rather than measurement. See this file's own Stage 5 comment.

Stage 6 (failover) is also NOT included by default. It promotes the target,
arms and inspects a fence, checks who owns the target's disks, and puts the
target back to `target` with a fresh sync -- it never stops a domain and
never reverses the pair. It is opt-in because it promotes a real replica:
it puts the target back afterwards and an EXIT trap does the same on a die
or a Ctrl+C, but a kill -9, or a way back that itself fails, leaves the
target `promoted` -- and a promoted target refuses EVERY later sync in the
estate, not just this harness's. Both this stage and Stage 7 wipe vmsync's
metadata off the domains they use before starting -- via virsh, not through
vmsync itself, so a broken write path cannot also break the reset -- and skip
with the exact remedy if that does not take. It needs TARGET_VMSYNC_BIN set
in the config (vmsync on the TARGET host): -promote refuses a remote libvirt
URI by design, so it must run where the domain is. Without that setting the
stage skips rather than failing. Note it runs THREE full syncs in total: its
own baseline plus two more the disk-ownership checks need, since each
property they test only happens when a disk file is created from scratch.

Stage 7 (fence-agent) is opt-in too, and is the most intrusive thing here:
it STOPS THE SOURCE VM. It runs real vmsync-agents in --standalone mode and
proves a fence is actually acted on, not merely written. It restores the
source's power state and both roles afterwards (and on a crash, via an EXIT
trap). Needs SOURCE_AGENT_BIN and TARGET_VMSYNC_BIN.

Stage 8 (verify-long) is opt-in and slow: it builds a replica the way a real
deployment does -- twenty incremental syncs carrying real guest writes --
then corrupts it part way along that chain and checks -verify still finds it.

Stage 9 (retention) IS a default. It covers -retention end to end and skips
cleanly, rather than failing, where the target filesystem cannot reflink.

Stage 10 (restore) is opt-in: it rolls the replica back to a restore point
and leaves replication paused mid-stage, clearing that and healing on the
way out.

Stage 11 (invert) is opt-in and is the OTHER stage that stops the source VM.
It has to: -invert refuses while the old source is running, since the
inversion would make it a replication target, and asserting that refusal is
part of what the stage tests. It shuts the source down gracefully, never
destroys it, and starts it again whatever happened.

Stage 12 (wedge) is opt-in: it makes one sync fail on purpose, then proves
the NEXT sync still succeeds -- that a failed run leaves nothing behind
(stale export, uncommitted overlay, half-written metadata) that would refuse
the run after it.

Stage 13 (checksum) is opt-in and covers the pre-commit integrity check --
the digest exchange with vmsync-bridge-helper that refuses to commit an
incremental sync's overlay when the target's bytes do not match what was
sent. It is the one stage written mainly as a NEGATIVE test, because that
check is ON by default and a check that silently never fires looks exactly
like a check that works: every other stage here would keep reporting PASS
either way. Five sub-tests: an ordinary sync must report the check ran and
matched; a helper reporting one falsified digest must fail the run, remove
the overlay and leave the base untouched; a helper too old to send a format
header must be reported as version skew rather than as a corrupt replica;
-no-checksum must genuinely skip the check; and -- the one that makes the
falsified-digest test mean anything -- GENUINELY corrupt bytes must be caught,
with the corruption proven absent from the base afterwards at the exact offset
it was written to. Neither corruption can be applied from outside, since the
check reads the target back inside one vmsync process: the falsified reply
comes from a wrapper script installed under /tmp on the TARGET host that runs
the real helper and edits its answer (removed on the way out whichever way the
stage ends), and the real corruption comes from vmsync's own
-test=corrupt-before-checksum, which writes into the image between the copy
finishing and the check reading it back. The difference matters, because a
vmsync hashing the wrong ranges or a helper hashing the overlay's backing file
would pass the shim test and fail the real one. Opt-in because two sub-tests
deliberately fail a sync, one substitutes the helper binary vmsync is pointed
at, and one corrupts real bytes (healing after itself where that leaves the
base damaged). Stage 1 passes -no-checksum on every cell so its transport
numbers are not carrying this check's cost; this stage is where that cost
belongs.

Stage 14 (verify-failure) is opt-in and tests what happens AFTER -verify finds
a difference -- stage 2 proves the difference is noticed, this proves the
notice outlives the process. It corrupts the replica, then asserts six things
in the order the state moves: the finding is written to the target domain
(verify_state/verify_failed_at); an ordinary sync is refused while it stands,
without being counted toward -reinit-after-failures; a plain -reinit is
refused too (it recopies but never verifies, so allowing it would move the
replica from "known bad" to "assumed good" while erasing the record); and
-verify-failure-reinit repairs it, with only a PASSING verify clearing the
record. That fourth sub-test drives the whole ladder unaided: the run it starts
is an incremental, which does not touch the tampered offset, so its own verify
fails and the recopy-and-re-verify fires for real. A fifth then covers the
branch a tamper cannot reach -- the repair's own verify failing, so vmsync
stops rather than trying a third time -- using -test=corrupt-after-commit, which
corrupts the replica after each copy is committed and so fails both rungs of
the ladder. A sixth runs last, on the record that fifth one deliberately leaves
standing, and asserts what keeping a record is ultimately FOR: a -promote
against a replica recorded as having failed verification is refused, by name in
the log rather than merely by a non-zero exit, and without leaving the domain
promoted -- while -force-promote still gets past it and records exactly what it
overrode. That last one needs TARGET_VMSYNC_BIN set (vmsync on the TARGET
host), since -promote refuses a remote libvirt URI by design, and skips rather
than failing without it. Opt-in because four of the six sub-tests deliberately
fail a sync, one deliberately corrupts the replica, and one promotes it --
putting the role straight back afterwards, since the stage's own heal is a sync
and a promoted domain refuses those.

Stage 15 (commit-barrier) is opt-in and proves the one property that needed a
multi-disk domain to state at all: when ONE disk fails, NO disk commits. Each
disk copies into its own overlay beside the base and checksums it there; only
once EVERY disk has got that far do the commits run. Before that barrier each
disk committed inside its own worker, so a domain whose third disk failed was
left with two disks at the new checkpoint and one at the old -- a replica no
restore point describes, and one that looks perfectly healthy from the
outside. The stage takes a baseline, dirties the guest, then fails a run on
purpose with -test=fail-last-disk, which refuses the last disk with everything
about it correct: its copy and its digest check both passed. The assertion is
made against the target's own base images rather than the log -- mtime, size
and allocated blocks for every base, before and after -- because qemu-img
commit writes the base, so a disk that committed cannot hide it. Not one
fingerprint may move. Two sub-tests guard the ends: the fault must actually
have fired (the injection line in the log AND at least two disks staged, so a
run that died before the barrier could not report a pass for a barrier it
never reached), and a clean incremental afterwards must still commit and move
the bases -- without which the stage would pass just as happily against a
vmsync that had stopped committing altogether. Opt-in because one sub-test
deliberately fails a sync; it also needs a source domain with two or more
qcow2 disks and skips cleanly without one, since on a single disk the barrier
has nothing to hold back.

Stage 16 (interrupted-reinit) is opt-in and covers the one failure a promotion
used to accept. A full copy -- `-reinit`, `-force-clean`, or any sync that
writes bases directly -- renames the good replica disks aside and writes new
ones with no overlay, while the target domain keeps its OLD metadata. A run
killed in that window leaves last_checkpoint, last_sync_timestamp,
replica_source and failure_count all still describing the replica that was
replaced, so every evidence check reads healthy and `-promote` boots a
half-written machine reporting an ordinary data-loss window -- with the
complete copy sitting unused in the `.vmsync-replaced-<unixtime>` files beside
it. The stage reaches that state with vmsync's own `-test=die-writing-base`,
which kills the process (exit 137, nothing unwound) once a base has been
created and written, and then asserts the whole ladder: the run died where the
fault says it did; the target carries `replica_incomplete` with ONE aside
stamp while last_checkpoint is untouched; there is exactly one
`.vmsync-replaced-<stamp>` per disk and they all share that one stamp;
`-promote` is REFUSED naming the interrupted rebuild and that exact suffix;
`-force-promote` gets past it and reports the window as unknown; putting the
aside files back restores the complete replica byte for byte and it can then
be force-promoted, while a plain promote is still refused because a rename on
the target tells vmsync nothing; and finally a rebuild run to completion
clears the record and a plain `-promote` is accepted again with a measured
window. It forces `-replaced-disk-action=rename` for its own runs whatever
REPLACED_DISK_ACTION says, because with `delete` there are no aside files and
three of those assertions would have nothing to look at; the setting is put
back on the way out. Needs TARGET_VMSYNC_BIN (`-promote` refuses a remote
libvirt URI by design) and skips rather than failing without it. Opt-in
because it deliberately leaves the target half-written, promotes it three
times and rebuilds it -- it puts the role back each time and an EXIT trap does
the same on a die or a Ctrl+C, but a kill -9 leaves the target promoted, and a
promoted target refuses EVERY later sync in the estate.

Stage 17 (journal) IS a default, and is cheap: one ordinary sync, no reinit.
It proves the action journal beside the replica's disks
(`<disk dir>/.vmsync-journal/<domain>.jsonl` on the TARGET host) is actually
being written -- one intent record before the verb acts, one outcome when it
stops, joined by (aid, seq) and in that order -- and that a sync which
finishes leaves no `replica_incomplete` behind. It is in the default list
because of what it guards: the journal's whole value is the record of an
action that DIED, where the intent is written and the outcome never is, and a
journal that had quietly stopped being written would look exactly like an
estate where nothing ever crashed. Every other stage here would keep reporting
PASS either way. It reads past the existing file rather than truncating it.

Stage 18 (colocated) is opt-in, and needs TARGET_DISK_PATH set. It proves that
two target domains sharing one replica directory keep independent restore point
histories. Restore points used to be keyed by that DIRECTORY rather than by the
domain, so every policy decision was taken over the union of both machines'
points: one domain's copy satisfied the other's interval floor (a replica could
go for days taking none), a retention count meant for one machine was spread
across several, the sweep of abandoned staging directories removed a
concurrently running sibling's in-flight set, and a -reinit of one replica
rm -rf'd every co-located replica's entire history in a single command. The
co-located domain is planted rather than replicated -- a second live pair would
race the first, and what has to be proved is only that this domain's sync never
touches directories that are not its own.

Stage 19 (leftovers) is opt-in, and needs TARGET_DISK_PATH set. It proves the
two halves of -reclaim-leftovers-after: that every run REPORTS the displaced sets
beside a replica whether or not reclaiming is on, and that reclaiming takes only
what it was asked for. The files are made by the DEFAULT -replaced-disk-action,
one full-size copy per disk per rebuild, sharing extents on the day they are made
and approaching a whole replica afterwards -- and before this existed nothing
removed or even named any of them, so the cost surfaced as an ENOSPC that failed
a commit for every VM on the DR host. Four of the sub-tests are negative, and
they are the ones worth having: a duration under the 24h floor must stop the run
before it acts, a fresh aside must survive a year-long duration, a co-located
domain's aside must be left alone (the sweep reads this domain's disks, not the
directory -- stage 18's lesson in a new reader), and a replica marked
replica_incomplete must have nothing reclaimed at all, because there the aside
set is the only complete copy of the replica there is. That last one is produced
with the same injected fault stage 16 uses, and the run that measures it is a
-reinit: with the marker set, a plain sync is refused long before the sweep, so
the whole check passed on nothing until 2026-10-22. It asserts the aged files by
NAME rather than by counting them, because the measuring rebuild sets a fresh
set aside of its own and a count is satisfied by that set standing in for the
one a broken sweep deleted. Three more checks hang off it: that the sweep said
it was standing down (as against never having run), that standing down is a
warning rather than a failed sync -- the run it happens inside is the one
repairing the replica -- and a control, an incremental afterwards, which must
reclaim those same files once the replica is whole again. Without the control,
"nothing was reclaimed" proves nothing about the marker.
Ages are faked by rewriting the unix stamp in
each name rather than by moving a clock: the stamp is what vmsync reads, and
moving the host's time would invalidate every other timestamp the replica carries.

Stage 20 (reinit-order) is opt-in, and is the ONLY stage that deliberately starts
a target domain. It proves that a reinit refused because the target is running
has destroyed nothing -- on either host. That check used to sit after the source's
checkpoint chain had already been dropped, so forgetting to shut the replica down
cost a full recopy of the whole machine, left replica_incomplete armed on a target
the run never touched, and with -force-clean undefined the target first and only
then noticed it was running (DomainExists uses LookupDomainByName, which still
finds a RUNNING domain after its definition is gone). The replica is started
PAUSED, which is what makes this safe to ship: libvirtsync.DomainActive is
`state != SHUTOFF`, so a paused domain trips the guard exactly like a running one
while the guest never executes an instruction, so it cannot write to the replica
or appear on the network as a second copy of a production machine. qemu does open
the images, so the stage rewrites the replica before it finishes. It skips
cleanly, saying which, when the target domain is absent, when the replica will
not boot on the DR host (a definition inherited from the source can name a bridge
or a CPU model that host does not have), or when the source carries no checkpoint
for the assertions to protect.

Stage 21 (lock-lease) is opt-in and needs TARGET_HOST. It proves the target stops
holding its run lock for a driver that has gone. The driver is SIGSTOPped rather
than killed, and that distinction is the stage: killing a process closes its
sockets, so the target gets a FIN and releases the lock promptly -- the case that
always worked. A stopped process keeps every socket open and sends nothing, which
is exactly what a partitioned or powered-off host looks like from the target, and
it needs no firewall rule and is fully reversible. With vmsync-bridge-helper on
the target the lock is leased and the target releases it once the heartbeats stop;
the stage checks it is still held BEFORE the lease is up, because a lock that goes
early can be handed to a promotion while the driver is still writing. It then
re-runs the same scenario with -bridge-helper-path pointing at nothing, and
asserts the opposite: an unleased lock is still held long afterwards, and
-break-target-lock refuses it because a shell lock records no holder to prove gone.
Both halves matter -- the second is what makes the WARNING every unleased run
prints worth trusting. Finally it resumes the stalled driver and checks it refuses
to commit, since by then the lock may belong to a promotion.

Stage 22 (redefine-probe) is a PROBE, not a test, and it is the only stage here that
grades libvirt rather than vmsync. vmsync implements none of what it exercises; the
stage asks whether it CAN be implemented, so its answer decides a design. The question:
-reinit cannot clear a vmsync-cpt-* bitmap that libvirt holds no checkpoint for while
the source is running, because qemu has the image open and qemu-img cannot write it. The
proposed way out is to ADOPT the orphan -- redefine checkpoint metadata naming the
existing bitmap, then delete that checkpoint so qemu removes the bitmap through its own
path. The stage manufactures a real orphan the way reality does (create a checkpoint,
then delete it --metadata, which is the documented orphan factory), then tries to adopt
it both from libvirt's own dumped xml and from an xml built by hand. The hand-built case
is the one that matters: a real orphan has no dumped xml anywhere, which is what makes it
an orphan. It needs a RUNNING source, and it repeats the sequence while PAUSED because
that is the state -reinit -start leaves a source in. It plants vmsync-cpt-099001, far
outside any real chain, and if it cannot clear it again it says so at WARNING with the
exact qemu-img command and the fact that -reinit will refuse until somebody runs it.
Every step logs what virsh and qemu-img actually said before any verdict is read from
it, and a check whose evidence is unreadable is recorded SKIP rather than passed --
where qemu-img reports no bitmap of a name, "the bitmap is gone" and "it was never
visible here" read identically. It makes its own starting point first, which is
DESTRUCTIVE: it deletes every libvirt checkpoint on the source, so the next sync for
that pair is a FULL one. Removing a leftover BITMAP additionally needs the domain
stopped, so that half needs the environment variable PROBE_MAY_STOP_SOURCE=yes, and
without it the stage stands down and prints the commands to do it by hand. Whether
the probe name is free is then confirmed with qemu rather than with the image, since
a bitmap made during the running qemu's life need not be in the image at all.

Stage 23 (reinit-orphan) checks that vmsync does what stage 22 proved it CAN do: it
seeds a -reinit (a plain full sync refuses to overwrite a target disk that is already
there), plants a checkpoint from a DEAD generation and drops libvirt's record of it,
and runs a plain -reinit over the orphan that leaves behind. The planted name carries
an obviously foreign generation token, vmsync-cpt-2510010000-dead-099001, which is the
opposite of what it used to be: the plant was vmsync-cpt-000001, the name the rebuild's
own chain would take, so the orphan collided and a clean exit was itself proof it had
been cleared. Generation tokens remove that collision -- a rebuild mints its own
generation and never asks for the orphan's name -- so the exit code can no longer see
it, and the stage observes the two things directly instead. qemu must no longer hold
the orphan's name afterwards, a question the collision version could not ask (a
successful rebuild used to hold that very name legitimately, so the answer could not
tell a surviving orphan from a healthy replica); and the rebuilt chain must carry a
generation token distinct from the orphan's, or a build that reused the dead chain's
token would pass everything else. It then checks that the sync after it is incremental,
since a rebuild that clears the orphan and leaves no usable chain has fixed nothing.
Last, it runs a -reinit over the opposite damage: a checkpoint libvirt lists and whose
bitmap does not exist, which is what a source host that lost power comes back with.
The route taken is recorded either way: the sweep after the chain drop, or the
self-healing retry inside StartBackup for when the sweep cannot see the bitmap --
the latter now reachable only within one generation, since a rebuilt chain cannot
collide. WHICH one did
the work is a finding about the host rather than a detail -- the retry means a fresh
bitmap is not in the image yet, the sweep means it was -- so the stage prints a ROUTE
line, quotes the line from vmsync's own log that decided it, and records an INFO row the
verdict ignores. There are THREE routes now, and the census one is tested first because it
and the plain sweep both end in the same log line: the retry, the sweep informed by qemu's
own bitmap list, and the sweep from the image alone. Which one ran says whether this host
writes a fresh bitmap into the file, and on the pair this was written against it does not --
so asking qemu is what makes a live orphan findable, and the stage grades that claim rather
than only recording it.

Three checks hang off the route. The monitor taint must be announced BEFORE it is paid,
because asking qemu marks the domain custom-monitor for the life of its run and only a
restart clears it, so an operator who finds that mark needs vmsync's log to explain it. On
the census route the planted bitmap must appear in the line naming what qemu holds that the
image does not, which is the end-to-end proof that the monitor read and not the qcow2
directory found it; on the image route that check is N/A rather than SKIP, because nothing
is missing -- that host simply flushed the bitmap out. And the unproven-absence warning is
graded three ways: absent when the audit found bitmaps, absent when qemu proved the absence,
and DUE when the audit came back empty with only the image having answered.
It prints an EVIDENCE block at each step the way stage 22 does. It
shares stage 22's helpers, and it cleans up by adopting and deleting rather than by
printing a recipe, because a bitmap left in the chain's name space would break every
later sync for the pair -- including the rest of the bench run. The sync it runs
afterwards carries -verify=fast, which reads the replica back and compares it against
the source: that is the only check in the stage about DATA rather than metadata, and it
is what would catch an incremental that copied too little because the bitmap surgery had
disturbed the tracking. Not qemu-img check, which needs the domain down -- shutting it
down would close the image cleanly and so describe a state the live operation did not
produce, and it validates structure rather than bitmap contents anyway.

Stage 24 (supervise) checks that the commands vmsync runs ON THE TARGET are supervised
by vmsync-bridge-helper, bounded where abandoning them is safe, and audible always. The
fault it covers is a target whose storage has wedged: such a command never returns, and
because sshd keeps answering keepalives without ever touching the disk, nothing on
vmsync's side notices -- the run parks indefinitely holding the target's run lock and an
open libvirt backup job on the source. Only a process on the target can signal it, which
is what the helper does. Seven sub-tests. An ordinary sync must carry the helper's verdict
for its target commands into vmsync's log, which proves the whole path end to end with
nothing tampered with and without which the other six would be testing a wrapper nobody
invoked. A run pointed at no helper must still take the old unbounded path and WARN that
it has, since that sentence is how an operator reading a parked run's log afterwards knows
why nothing bounded it. Then two sub-tests install a wrapper at -bridge-helper-path that
hijacks exactly one target command -- the runtime-directory mkdir, the first and cheapest
supervised command of a run, matched on vmsync's own -label text rather than on all of
them, since every supervised command would otherwise inherit the probe's delay: one
replaces it with a command that cannot finish under a three-second limit, and the run
FAILING is the pass condition, because before this existed that situation was a sync that
never returned at all; the other lets the real command finish and then lingers past one
reporting interval with no limit at all -- the setting a qemu-img commit runs under -- so
what is tested is only whether the wait was visible, and whether the liveness line names
the child's /proc state, which is the field that turns "the target is slow" into a
diagnosis. The killed sub-test also checks the target is left with no surviving process,
since a signal that reached the shell alone and not its process group is the exact leak
supervision exists to prevent. Three further sub-tests cover the PROGRESS bound, which
asks whether a command is doing anything rather than how long it has taken: one that a
command doing nothing is signalled while one still working is not, which is the only
evidence the bound discriminates; one that a command under -stall-warn (what qemu-img
commit runs under, since a commit interrupted part-way leaves the base image in a state
no later run can describe) is reported and never signalled; and one that a child which
setsid()s out of the process group -- a real qemu-nbd --fork -- is still found through
/proc and still killed, with the same probe minus the flag as a control to prove it is
the flag doing the killing. Opt-in: one sub-test fails a sync on purpose, one spends a
reporting interval waiting on purpose (BENCH_SUPERVISE_BEAT_WAIT, default 75s), the
progress ones spend two intervals each and can be skipped with BENCH_SUPERVISE_STALL=no,
and all of them temporarily point vmsync at a wrapper instead of the real helper.

Stage 25 (exclude) checks the `exclude` metadata field: the one field in vmsync's
namespace an operator writes and vmsync only reads. `exclude=report-only` leaves a
domain inventoried and reported but never synced, scheduled, fenced or operated on;
`exclude=fully-ignored` removes it from the agent's view as well. The Go tests cover
the decision, the assessment and the gates. What they cannot cover is whether the
field an OPERATOR writes is the field vmsync READS, and that is what this stage is
for: the engine writes its metadata children unprefixed, `virsh metadata --set`
writes them prefixed because virsh applies the --key prefix itself, and the first
version of the documentation told operators to pass a payload virsh stored as
<vmsync:vmsync:vmsync> -- double-prefixed, accepted with "Metadata modified", and
read by nothing. Every unit test passed throughout, because every unit test built
the XML the way vmsync writes it. Seven sub-tests, all engine-side: the pair syncs
before anything is excluded, so a later refusal means the exclusion rather than a
broken fixture; the documented virsh command produces metadata vmsync reads back and
an element that is not double-prefixed; a sync is refused, names the field and leaves
the replica's last_checkpoint untouched; the refusal is NOT counted toward
failure_count, since an administrative decision is not a broken sync and counting it
would make an excluded replica slowly unpromotable; -explain-domain still runs on the
excluded domain and says why, which is the whole point of exempting it; an
unrecognised value still refuses, fail-closed; and removing the field makes the pair
sync again, which is the property that makes the feature usable at all. It writes to
the bench SOURCE domain, so it restores the element verbatim on EXIT as well as
RETURN -- an exclusion left behind would refuse every sync in every later stage.

Stage 28 (ignore-disk) is opt-in and is the only stage that changes the SOURCE
domain's device list: it attaches a raw disk, which is the one thing vmsync now
refuses to replicate, and detaches it again from a RETURN/EXIT trap. Run it on a
fixture you are willing to have a disk attached to and detached from.

It stands down rather than running if the source ALREADY carries a non-qcow2
disk -- planting a second one would leave two to clean up and make every
assertion ambiguous about which was refused. If a run dies badly enough to leave
the planted disk attached, EVERY later stage's syncs are refused and nothing
names the cause: the warning the stage prints on its way out says exactly which
virsh command removes it.

Seven sub-tests: the refusal fires and names the disk, its format and its path;
-ignore-disk lets the run through and leaves the disk in the replica's
definition with the source's own path; -drop-disk lets it through and removes
the element; each records its own metadata field on the replica; a dropped disk
does NOT trip the configuration-loss warning; a transposed device name is
refused and lists the devices the domain has; and the same device in both flags
is refused.

Stage 27 (qmp-census) is a PROBE, like stage 22, and asks the PLATFORM rather than
grading vmsync: a FAIL is this libvirt and this qemu answering differently from the
host the bitmap census was measured on. vmsync asks qemu directly for a domain's
dirty-bitmap list, because no supported libvirt API enumerates them and the qcow2
directory cannot show a bitmap made during the running qemu's life. Everything about
PARSING that answer is unit-tested against a captured reply; what no unit test can
reach is whether this host still behaves the way the design assumes, which is also
exactly what would change silently under a libvirt upgrade. Six checks: the monitor
answers the query at all; the reply still keys each node by its disk's file path,
which is the only key the mapping uses and never the node name, whose number does
not follow disk order; the bitmaps still sit on the qcow2 node and not on the
protocol child, which reports the same path and would otherwise be counted twice for
one disk; qemu still reports a bitmap the image does not carry, which is the premise
the whole route exists for, asserted here directly rather than inferred from stage 23
clearing something; a read-only connection is still refused, which is what vmsync's
own degradation path is written on; and libvirt still records the taint once per
domain RUN rather than per call, because that is the difference between one log line
per guest boot and one per reinit. It is READ-ONLY apart from one seeding sync: the
live chain's own bitmap is already a bitmap qemu holds and the image lacks, so there
is no fixture to plant and nothing to clean up -- a stage that cannot leave a mess
cannot leave one behind on a failure either.
EOF
}

while [ $# -gt 0 ]; do
        case "$1" in
        -c | --config)
                CONF="$2"
                shift 2
                ;;
        -s | --scenarios)
                SCENARIOS="$2"
                shift 2
                ;;
        --only)
                ONLY_PATTERN="$2"
                shift 2
                ;;
        --stages)
                STAGES="$2"
                shift 2
                ;;
        --dry-run)
                DRY_RUN=yes
                shift
                ;;
        --version)
                # Before any config is read and long before anything is
                # written, so this is safe to run against a deployed copy on a
                # host in the middle of other work.
                printf 'bench.sh %s\n' "$(bench_ident)"
                exit 0
                ;;
        -h | --help)
                usage
                exit 0
                ;;
        *)
                die "unknown argument: $1 (see --help)"
                ;;
        esac
done

[ -f "$CONF" ] || die "config file not found: $CONF (copy bench.conf.example to bench.conf and edit it)"
# shellcheck source=/dev/null
source "$CONF"
[ -f "$SCENARIOS" ] || die "scenarios file not found: $SCENARIOS"

: "${VMSYNC_BIN:?set in $CONF}"
: "${SOURCE_URI:?set in $CONF}"
: "${TARGET_URI:?set in $CONF}"
: "${SOURCE_DOMAIN:?set in $CONF}"
: "${TARGET_DOMAIN:?set in $CONF}"
: "${SOURCE_HOST:?set in $CONF}"
: "${TARGET_HOST:?set in $CONF}"
# Required like the hosts it reaches them as, and for a reason worth stating:
# every ssh_host_cmd builds its destination from it, so a conf without it used
# to end the run on an unbound variable inside a call whose stderr the caller
# had redirected -- exit 1, nothing printed, from a harness that had reported
# five healthy preflight lines. bench.conf.example ships it uncommented, so an
# omission is a mistake rather than a choice.
: "${SSH_USER:?set in $CONF (every remote command and tunnel authenticates as this user; bench.conf.example ships SSH_USER=root)}"
: "${TAMPER_DISK_DEV:?set in $CONF}"
: "${TAMPER_OFFSET:?set in $CONF}"
: "${TAMPER_LENGTH:?set in $CONF}"
: "${RESULT_DIR:?set in $CONF}"
SOURCE_LOCAL="${SOURCE_LOCAL:-yes}"

# --- what -reinit does with the disk it replaces -----------------------------

# `delete` here, though vmsync itself defaults to `rename`, and the difference
# is about which risk applies where.
#
# vmsync is right to default to renaming: the target of a -reinit may be a
# former primary whose disks still hold everything written after the last
# successful sync, and that is unrecoverable once deleted. None of that is true
# of this harness's target, which bench.conf.example insists must be a
# disposable, dedicated test VM and which this script deletes and recreates
# dozens of times per run anyway.
#
# What IS true here is the cost. Every -reinit leaves a full-size aside copy
# that, as the flag's own help says, is never reaped automatically -- and this
# harness reinits constantly: once per verify sub-test, once per heal, four
# times in Stage 8 alone. On a multi-GB disk that fills TARGET_DISK_PATH partway
# through a long run, and the failure surfaces as a confusing mid-stage sync
# error rather than as "you are out of disk".
REPLACED_DISK_ACTION="${REPLACED_DISK_ACTION:-delete}"
case "$REPLACED_DISK_ACTION" in
delete | rename) ;;
*) die "$CONF: REPLACED_DISK_ACTION must be 'delete' or 'rename', not '$REPLACED_DISK_ACTION'" ;;
esac

# --- tamper placement --------------------------------------------------------

TAMPER_MODE="${TAMPER_MODE:-random}"
TAMPER_BAND_START="${TAMPER_BAND_START:-$TAMPER_OFFSET}"
TAMPER_BAND_END="${TAMPER_BAND_END:-0}" # 0 = up to the disk's virtual size
# 64 KiB, not 512, and that floor is load-bearing rather than cautious.
# nbdsync reports mismatches at a 4096-byte granularity (mismatchScanGranularity
# in pkg/nbdsync/nbd.go), so anything under 4 KiB is indistinguishable from a
# 4 KiB tamper and buys no coverage at all.
#
# 64 KiB specifically is a realism choice, not a detection threshold. No mode
# reconciles a reported range against a dirty bitmap -- every mode compares
# against the same frozen snapshot the copy read from, so a tamper of any size
# is reported. A mode that did discard a reported range overlapping a region
# the guest had written would take those regions from a dirty bitmap at qemu's
# default 64 KiB granularity, and a smaller tamper could be swallowed whole.
# The floor is kept because a tamper at bitmap granularity is the more
# realistic corruption shape, not because a smaller one would be missed.
TAMPER_LENGTH_MIN="${TAMPER_LENGTH_MIN:-65536}"
TAMPER_LENGTH_MAX="${TAMPER_LENGTH_MAX:-262144}"
TAMPER_ALIGN="${TAMPER_ALIGN:-4096}"
TAMPER_PATTERN="${TAMPER_PATTERN:-0xAA}"
TAMPER_SEED="${TAMPER_SEED:-}"

case "$TAMPER_MODE" in
random | fixed) ;;
*) die "$CONF: TAMPER_MODE must be 'random' or 'fixed', not '$TAMPER_MODE'" ;;
esac

# Plain decimal byte counts only, for everything this script does arithmetic
# on. qemu-io accepts k/M/G suffixes, so they are a tempting thing to write
# here, but $(( 100M )) is a bash syntax error, and under `set -e` that ends
# the run with a bare arithmetic complaint rather than anything actionable.
for _v in TAMPER_OFFSET TAMPER_LENGTH TAMPER_BAND_START TAMPER_BAND_END \
	TAMPER_LENGTH_MIN TAMPER_LENGTH_MAX TAMPER_ALIGN; do
	case "${!_v}" in
	'' | *[!0-9]*)
		die "$CONF: $_v must be a plain decimal byte count, not '${!_v}' -- size suffixes like 100M are not accepted here (write 104857600)"
		;;
	esac
done
unset _v

# A zero fill is a content no-op wherever the source already reads as zero,
# and undetectable by every verify mode by design -- so a run configured that
# way would report "verify missed it" for a corruption that was never there.
case "$TAMPER_PATTERN" in
0x00 | 0x0 | 0) die "$CONF: TAMPER_PATTERN must be non-zero -- a zero fill is undetectable wherever the source already reads as zero" ;;
esac

[ "$TAMPER_LENGTH_MIN" -le "$TAMPER_LENGTH_MAX" ] \
	|| die "$CONF: TAMPER_LENGTH_MIN ($TAMPER_LENGTH_MIN) exceeds TAMPER_LENGTH_MAX ($TAMPER_LENGTH_MAX)"
[ "$TAMPER_ALIGN" -gt 0 ] || die "$CONF: TAMPER_ALIGN must be positive"

# --- guest dirtying ----------------------------------------------------------

GUEST_DIRTY="${GUEST_DIRTY:-yes}"
GUEST_DIRTY_PATH="${GUEST_DIRTY_PATH:-/var/tmp/vmsync-bench-dirty}"
GUEST_DIRTY_MIB="${GUEST_DIRTY_MIB:-64}"
# How long to wait for the source's guest agent to come up before giving up on
# it. Stages that need the agent restart the source (or follow a stage that
# did), and `virsh start` returns while the guest is still booting -- see
# wait_for_guest_agent. Raise it for a guest that boots slowly; the wait costs
# nothing when the agent is already answering.
GUEST_AGENT_TIMEOUT="${GUEST_AGENT_TIMEOUT:-120}"
[ "$GUEST_AGENT_TIMEOUT" -ge 0 ] 2>/dev/null || die "$CONF: GUEST_AGENT_TIMEOUT must be a non-negative integer"

# --- domain lifecycle waits --------------------------------------------------

# The budgets that bound a domain stopping, or coming back. Checked here so a
# typo ends the run at startup naming the line of bench.conf to fix, instead of
# reaching an integer comparison mid-stage where the most it can do is warn.
# graceful_shutdown and wait_for_domain_ready still validate their own
# arguments, because lib/common.sh is sourced by things that are not bench.sh;
# this is the layer that knows the setting's NAME.
#
# Defaulted here and only here. The call sites pass these through unchanged, so
# the default has one home and no second copy to drift from it.
TARGET_SHUTDOWN_WAIT_SECONDS="${TARGET_SHUTDOWN_WAIT_SECONDS:-120}"
[ "$TARGET_SHUTDOWN_WAIT_SECONDS" -ge 0 ] 2>/dev/null || die "$CONF: TARGET_SHUTDOWN_WAIT_SECONDS must be a non-negative integer of seconds"
SOURCE_SHUTDOWN_WAIT_SECONDS="${SOURCE_SHUTDOWN_WAIT_SECONDS:-120}"
[ "$SOURCE_SHUTDOWN_WAIT_SECONDS" -ge 0 ] 2>/dev/null || die "$CONF: SOURCE_SHUTDOWN_WAIT_SECONDS must be a non-negative integer of seconds"
SOURCE_READY_WAIT_SECONDS="${SOURCE_READY_WAIT_SECONDS:-180}"
[ "$SOURCE_READY_WAIT_SECONDS" -ge 0 ] 2>/dev/null || die "$CONF: SOURCE_READY_WAIT_SECONDS must be a non-negative integer of seconds"

# --- Stage 8 (verify-long) ---------------------------------------------------

# Copies per MODE, not per stage: each mode gets its own chain, because the
# -reinit that heals a tamper also destroys the chain (see stage_verify_long).
VERIFY_LONG_COPIES="${VERIFY_LONG_COPIES:-20}"
VERIFY_LONG_MODES="${VERIFY_LONG_MODES:-fast full qemu-img}"

for _m in $VERIFY_LONG_MODES; do
	case "$_m" in
	fast | full | qemu-img) ;;
	*) die "$CONF: VERIFY_LONG_MODES may only contain fast, full or qemu-img -- got '$_m'" ;;
	esac
done
unset _m
[ "$VERIFY_LONG_COPIES" -ge 1 ] 2>/dev/null || die "$CONF: VERIFY_LONG_COPIES must be a positive integer"

if [ "$DRY_RUN" != yes ]; then
        [ "${I_UNDERSTAND_THIS_IS_DESTRUCTIVE:-no}" = yes ] \
                || die "$CONF: set I_UNDERSTAND_THIS_IS_DESTRUCTIVE=yes to run for real (or pass --dry-run to just print commands)"
fi

# --- setup ---------------------------------------------------------------

mkdir -p "$RESULT_DIR"
RUN_ID="$(date +%Y%m%d-%H%M%S)"
RUN_DIR="$RESULT_DIR/$RUN_ID"
mkdir -p "$RUN_DIR/logs" "$RUN_DIR/prom"
CSV="$RUN_DIR/results.csv"
results_init "$CSV"

# Written to a file of its own as well as into the report, because the report is
# the thing that gets pasted into a ticket and the file is the thing a later
# script can read. Not a results.csv row: every row there is a check, and
# stage_verdict counts rows.
BENCH_IDENT="$(bench_ident)"
printf '%s\n' "$BENCH_IDENT" > "$RUN_DIR/bench-ident.txt"

# Seeded from the run id when unset, and logged either way. A randomly placed
# corruption is only worth having if the exact sequence can be replayed: rerun
# with TAMPER_SEED=<this value> and every draw below repeats identically.
TAMPER_SEED="${TAMPER_SEED:-$RUN_ID}"

log "vmsync benchmark harness -- run id $RUN_ID"
log "harness: $BENCH_IDENT"
log "config: $CONF"
log "scenarios: $SCENARIOS"
log "results directory: $RUN_DIR"
if [ "$TAMPER_MODE" = random ]; then
	log "tamper placement: random, seed $TAMPER_SEED -- rerun with TAMPER_SEED=$TAMPER_SEED to reproduce this run's corruptions exactly"
else
	log "tamper placement: fixed, offset $TAMPER_OFFSET length $TAMPER_LENGTH"
fi
[ "$DRY_RUN" = yes ] && log "DRY RUN: no vmsync/ssh/qemu-io commands will actually execute"

# --- preflight -------------------------------------------------------------

preflight() {
        # Before the dry-run skip, because it reads nothing but the config and a
        # dry run is exactly when somebody is checking what the real one would
        # do. Everything below this needs a host to ask.
        preflight_transport
        if [ "$DRY_RUN" = yes ]; then
                log "preflight: skipped entirely (--dry-run needs nothing but bash itself)"
                return
        fi

        command -v "$VMSYNC_BIN" >/dev/null 2>&1 || die "vmsync binary not found or not executable: $VMSYNC_BIN"
        command -v virsh >/dev/null 2>&1 || die "virsh not found locally -- needed to introspect domains via the qemu+ssh:// URIs"
        command -v xmllint >/dev/null 2>&1 || die "xmllint not found locally (libxml2-utils/libxml2 package) -- needed to read domain XML reliably"
        command -v awk >/dev/null 2>&1 || die "awk not found"
        command -v ssh >/dev/null 2>&1 || die "ssh not found"
        command -v md5sum >/dev/null 2>&1 || die "md5sum not found -- used to draw reproducible random tamper offsets (see TAMPER_SEED). Set TAMPER_MODE=fixed in $CONF to avoid needing it."
        # -verify=qemu-img shells out to `qemu-img compare` on the host running
        # vmsync, not on either hypervisor (pkg/disk/disk.go's CompareImages).
        # Missing it locally makes that one mode fail for a reason that has
        # nothing to do with the replica.
        command -v qemu-img >/dev/null 2>&1 || die "qemu-img not found locally -- -verify=qemu-img runs it on this host to compare the two NBD exports"

        domain_exists "$SOURCE_URI" "$SOURCE_DOMAIN" || die "source domain '$SOURCE_DOMAIN' not found via $SOURCE_URI${VIRSH_ERR:+: $VIRSH_ERR}"
        if domain_exists "$TARGET_URI" "$TARGET_DOMAIN"; then
                require_dom_shutoff "$TARGET_URI" "$TARGET_DOMAIN" "target"
        elif ! virsh_err_is_not_found; then
                warn "could not query target domain '$TARGET_DOMAIN' via $TARGET_URI: $VIRSH_ERR"
        fi
        [ -n "$TARGET_DISK_PATH" ] || warn "TARGET_DISK_PATH is empty -- target disk path resolution (used for tampering) is only reliable when the source has no active external snapshot. Recommended: always set TARGET_DISK_PATH in $CONF."

        preflight_bridge_helper
        preflight_target_vmsync
        log "preflight OK"
}

# preflight_transport says which transport flags every stage except the matrix
# will actually use, once per run.
#
# BECAUSE THE DEFAULT IS A REPLACEMENT, NOT A MERGE. BENCH_SYNC_EXTRA is
# `${BENCH_SYNC_ARGS--compress}`, so a rig that has to set BENCH_SYNC_ARGS at
# all -- and a session-libvirt rig must, for -target-disk-owner=off alone --
# silently loses the -compress default and copies uncompressed for the rest of
# its life. Nothing in the report said so: the flags appear in every logged
# command line, where an absence is not something a reader notices.
#
# A plain line and not a warning: running uncompressed is a legitimate choice,
# and a warning on every run of a deliberate configuration is one nobody reads.
# What was missing was the statement, not an opinion about it.
preflight_transport() {
	local flag have_bridge=no
	if [ ${#BENCH_SYNC_EXTRA[@]} -gt 0 ]; then
		for flag in "${BENCH_SYNC_EXTRA[@]}"; do
			case "$flag" in
			-compress | -compress=* | -netbuffer | -netbuffer=*) have_bridge=yes ;;
			esac
		done
	fi
	if [ "$have_bridge" = yes ]; then
		log "transport: stages other than the matrix add ${BENCH_SYNC_EXTRA[*]} -- bridged, so they need vmsync-bridge-helper on $TARGET_HOST and a writable bridge state directory there"
		return 0
	fi
	if [ -z "${BENCH_SYNC_ARGS+x}" ]; then
		log "transport: no BENCH_SYNC_ARGS in $CONF, so stages other than the matrix take the -compress default"
		return 0
	fi
	log "transport: stages other than the matrix copy UNCOMPRESSED -- BENCH_SYNC_ARGS in $CONF is \"${BENCH_SYNC_ARGS}\", which REPLACES the harness's -compress default rather than adding to it. Put -compress back in that line to restore it."
}

# preflight_target_vmsync reports what vmsync is on the TARGET host, which is
# a different binary from the one this harness runs locally.
#
# It needs its own check because of which binary runs what. -promote,
# -update-role and -release-promotion all act on the domain where it lives, so
# every failover stage invokes TARGET_VMSYNC_BIN over ssh rather than the local
# $VMSYNC_BIN -- stages 6, 7, 14 and 16 among them. Stage 6 tests only that the
# variable is non-empty, and until this function nothing compared its version
# at all: preflight_bridge_helper compares the local vmsync against the
# target's vmsync-bridge-helper, a different binary again.
preflight_target_vmsync() {
	local vmsync_version target_version
	# Unset is not this function's business -- stage 6 reports that case
	# itself, with the remedy, and the other stages skip on it.
	[ -n "${TARGET_VMSYNC_BIN:-}" ] || return 0

	if ! ssh_host_cmd "$TARGET_HOST" "test -x '$TARGET_VMSYNC_BIN'" >/dev/null 2>&1; then
		warn "vmsync is not present (or not executable) at $TARGET_VMSYNC_BIN on $TARGET_HOST. The failover stages run vmsync THERE, not here, so stages 6, 7, 14 and 16 will skip or fail. Deploy it, or correct TARGET_VMSYNC_BIN in $CONF."
		return 0
	fi

	vmsync_version="$(version_from "$("$VMSYNC_BIN" -version 2>&1)")"
	target_version="$(version_from "$(ssh_host_cmd "$TARGET_HOST" "'$TARGET_VMSYNC_BIN' -version" 2>&1)")"

	if [ -z "$target_version" ]; then
		warn "vmsync at $TARGET_VMSYNC_BIN on $TARGET_HOST exists but would not report a version, so this harness cannot tell whether the failover stages are testing the build you just made. Check it runs there by hand."
	elif [ -n "$vmsync_version" ] && [ "$target_version" != "$vmsync_version" ]; then
		warn "version skew: vmsync is $vmsync_version here but $target_version at $TARGET_VMSYNC_BIN on $TARGET_HOST. The failover stages run the TARGET's binary, so stages 6, 7, 14 and 16 are testing $target_version no matter what was rebuilt here -- and when they fail, the report reads as an engine regression. Rebuild and redeploy to $TARGET_HOST before trusting them."
	else
		log "preflight: vmsync $target_version at $TARGET_VMSYNC_BIN on $TARGET_HOST matches vmsync -- the failover stages run the current build"
	fi
	return 0
}

# bridge_helper_path -> the ONE vmsync-bridge-helper path this whole harness
# uses: the one it checks in the preflight, the one the checksum shims wrap, and
# the one it passes to every vmsync it launches as -bridge-helper-path.
#
# It is resolved in one place and passed EXPLICITLY rather than left to any
# side's default, because BRIDGE_HELPER_PATH may name anything -- a helper built
# for the run, one in a home directory, a wrapper -- and the preflight, the
# checksum shims and every vmsync launch have to name the SAME binary. Resolve
# it twice and the preflight version-checks a binary vmsync never opens, then
# reports "integrity check available" for a helper that was not the one in use:
# the same shape of false green as testing a stale vmsync, and just as
# invisible. Passing it everywhere means the binary this harness verified is
# provably the binary the runs used.
#
# The fallback below equals vmsync's own flag default, which is where the
# packages install the helper. That agreement is convenient, not relied on:
# nothing here reads vmsync's default, so the two can be compared but never
# substituted for each other.
bridge_helper_path() {
	printf '%s\n' "${BRIDGE_HELPER_PATH:-/usr/bin/vmsync-bridge-helper}"
}

# version_from OUTPUT -> the bare version string in a `-version` line, or empty.
#
# Not a plain `$(binary -version)`, because vmsync does not print its version on
# stdout. `cfg.ShowVersion` goes through `trace.Info` (cmd/vmsync/main.go), and
# pkg/trace is Go's `log` package with `log.LstdFlags` -- so the value arrives on
# STDERR, wrapped in a log line:
#
#     2026/10/06 09:21:04 INFO vmsync Version: 0.50-2026100401-beta
#
# A `$(... 2>/dev/null)` therefore captures the empty string. That is not a
# hypothetical: preflight_bridge_helper compared `$vmsync_version` against the
# helper's, found it empty, skipped the comparison and logged "matches vmsync"
# having compared nothing -- for every run this harness has ever made.
# vmsync-bridge-helper prints plainly on stdout, which is exactly why it went
# unnoticed: the half that worked produced a version, and the half that did not
# produced "" and was silently treated as "nothing to compare".
#
# Callers pass BOTH streams in (`2>&1`). This takes the last whitespace-separated
# field of the first line that starts with a digit, which handles the log-wrapped
# form, a bare version, and a `<name> <version>` form alike -- and discards the
# SSH login banner the target hosts print on stderr, whose lines end in `|`,
# `-` or a word.
version_from() {
	printf '%s\n' "$1" | tr -d '\r' | awk '{ print $NF }' | grep -m1 -E '^[0-9]' || true
}

# vmsync_said OUTPUT -> only the lines vmsync itself printed.
#
# A remote invocation captured with 2>&1 brings back the target host's SSH
# login banner as well, and vmsync's own output is on that same stream
# (pkg/trace is Go's log package, which writes to stderr). So a diagnostic
# built from the raw capture quotes the banner and buries the reason -- which
# is precisely what stage 21's break-lock failure reported on 2026-10-06: two
# hundred characters of "UNAUTHORIZED ACCESS TO THIS DEVICE" and not one word
# from vmsync, leaving the actual refusal unreadable.
#
# Every line vmsync prints is prefixed by log.LstdFlags' "YYYY/MM/DD HH:MM:SS "
# and no banner line is, so the timestamp is the discriminator. Keep 2>&1 at
# the call sites -- the message wanted is genuinely on stderr -- and filter
# here instead.
vmsync_said() {
	printf '%s\n' "$1" | tr -d '\r' \
		| grep -E '^[0-9]{4}/[0-9]{2}/[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2} ' || true
}

# preflight_bridge_helper reports what vmsync-bridge-helper is on the target
# and whether its version matches the vmsync under test.
#
# Reported rather than fatal, because a run without the helper is legitimate
# -- but only one that asks for nothing needing it, and that window is
# narrower than this preflight used to claim.
#
# WHAT IT USED TO SAY. "A stale helper does not fail anything, it silently
# turns the check off for every run in the report." That stopped being true
# when the pre-commit integrity check stopped being tied to bridging. The
# check is on by DEFAULT, and a run that did not pass -no-checksum is REFUSED
# when the helper is absent or version-skewed (cmd/vmsync/helperrefusal.go).
# So a skewed helper does not quietly weaken this report, it fails every sync
# in it -- louder, and far easier to misread as a vmsync defect if this
# preflight has just promised the opposite. -compress/-netbuffer are refused
# independently of that, and -no-checksum does not get past them.
preflight_bridge_helper() {
	local helper vmsync_version helper_version
	helper="$(bridge_helper_path)"

	if ! ssh_host_cmd "$TARGET_HOST" "test -x '$helper'" >/dev/null 2>&1; then
		warn "vmsync-bridge-helper is not present (or not executable) at $helper on $TARGET_HOST. Every sync in this report will be REFUSED unless BENCH_SYNC_ARGS carries -no-checksum -- the pre-commit integrity check is on by default and needs that binary -- and -compress/-netbuffer cannot run at all, with or without -no-checksum. Deploy it, set BRIDGE_HELPER_PATH in $CONF, or put -no-checksum in BENCH_SYNC_ARGS and take any compression flag out of it."
		return 0
	fi

	vmsync_version="$(version_from "$("$VMSYNC_BIN" -version 2>&1)")"
	helper_version="$(version_from "$(ssh_host_cmd "$TARGET_HOST" "'$helper' -version" 2>&1)")"

	if [ -z "$helper_version" ]; then
		warn "vmsync-bridge-helper at $helper on $TARGET_HOST exists but would not report a version, which vmsync treats exactly like an absent helper -- so every sync will be refused unless BENCH_SYNC_ARGS carries -no-checksum. Check it runs there by hand."
	elif [ -n "$vmsync_version" ] && [ "$helper_version" != "$vmsync_version" ]; then
		warn "version skew: vmsync is $vmsync_version but vmsync-bridge-helper at $helper on $TARGET_HOST is $helper_version. vmsync refuses a mismatched helper exactly as it refuses an absent one, so every sync in this report will FAIL unless BENCH_SYNC_ARGS carries -no-checksum (and -compress/-netbuffer cannot run either way). Rebuild and redeploy the helper."
	else
		log "preflight: vmsync-bridge-helper $helper_version at $helper on $TARGET_HOST matches vmsync -- integrity check available"
	fi
	return 0
}

# --- vmsync invocation -----------------------------------------------------

# vmsync_common_args [IODEPTH_OVERRIDE] populates the global array
# VMSYNC_ARGS with the flags every invocation always needs -- including
# exactly ONE -io-depth: IODEPTH_OVERRIDE if given (Stage 1 passes its own
# per-combination value), otherwise the fixed default from $CONF. Every
# call site appends its own scenario-specific flags after this.
vmsync_common_args() {
        local iodepth="${1:-${IO_DEPTH:-8}}"
        VMSYNC_ARGS=(
                -source-uri "$SOURCE_URI"
                -target-uri "$TARGET_URI"
                -source-domain "$SOURCE_DOMAIN"
                -target-domain "$TARGET_DOMAIN"
                -io-depth "$iodepth"
        )
        [ -n "${TARGET_DISK_PATH:-}" ] && VMSYNC_ARGS+=(-target-disk-path "$TARGET_DISK_PATH")
        # The setting existed and reached only the orphan-export sweep, which
        # reads ${TARGET_RUNTIME_DIR:-/run/vmsync} to know where to look. It
        # never reached vmsync, so a conf that set it was swept in one place
        # and ignored in the other: every run still used /run/vmsync, and on a
        # host where that is not writable -- any run not as root -- every sync
        # failed on `mkdir /run/vmsync` while the harness looked elsewhere for
        # the exports it had just told vmsync not to put there.
        [ -n "${TARGET_RUNTIME_DIR:-}" ] && VMSYNC_ARGS+=(-target-runtime-dir "$TARGET_RUNTIME_DIR")
        [ -n "${SSH_USER:-}" ] && VMSYNC_ARGS+=(-ssh-user "$SSH_USER")
        [ -n "${SSH_KEY:-}" ] && VMSYNC_ARGS+=(-ssh-key "$SSH_KEY")
        [ -n "${SSH_PORT:-}" ] && VMSYNC_ARGS+=(-ssh-port "$SSH_PORT")
        [ -n "${SSH_KNOWN_HOSTS:-}" ] && VMSYNC_ARGS+=(-ssh-known-hosts "$SSH_KNOWN_HOSTS")
        # Always, not only when BRIDGE_HELPER_PATH is set: one resolution of the
        # path has to reach the preflight, the checksum shims and every launch,
        # or the harness verifies one helper and the runs open another. See
        # bridge_helper_path.
        VMSYNC_ARGS+=(-bridge-helper-path "$(bridge_helper_path)")
        [ -n "${REPLACED_DISK_ACTION:-}" ] && VMSYNC_ARGS+=(-replaced-disk-action "$REPLACED_DISK_ACTION")
        return 0
}

# run_vmsync SCENARIO PHASE EXTRA_ARGS... -> runs vmsync with the common
# args plus EXTRA_ARGS, times it end to end, captures stdout+stderr to a
# per-run log, and records one results.csv row. Sets RUN_RC, RUN_LOG,
# RUN_WALL_SECONDS, RUN_PROM for the caller to inspect (e.g. to grep the
# log for "starting full pull backup" vs "starting incremental pull
# backup", to decide whether a non-zero exit was actually the expected
# outcome as the verify+tamper tests do, or to read a specific metric back
# out of RUN_PROM via prom_sum as the external-snapshot test does).
#
# A non-zero vmsync exit is NOT treated as a harness error here -- several
# scenarios (verify+tamper) expect one. Callers decide what a given exit
# code means for their own scenario.
run_vmsync() {
        local scenario="$1" phase="$2"
        shift 2
        local prom_file="$RUN_DIR/prom/${scenario}.${phase}.prom"
        local log_file="$RUN_DIR/logs/${scenario}.${phase}.log"
        RUN_LOG="$log_file"
        RUN_PROM="$prom_file"

        # Pull a "-io-depth VALUE" pair out of EXTRA_ARGS, if present (Stage 1
        # passes its own per-combination value this way) -- vmsync_common_args
        # is given it as an override so exactly ONE -io-depth ever ends up on
        # the command line, instead of the fixed default AND the scenario's
        # own value both landing on it back to back (harmless to vmsync itself,
        # whose flag parser just lets the last one win, but it made every
        # printed command line and results.csv entry needlessly confusing).
        local -a extra=()
        local iodepth_override=""
        while [ $# -gt 0 ]; do
                if [ "$1" = "-io-depth" ] && [ $# -ge 2 ]; then
                        iodepth_override="$2"
                        shift 2
                else
                        extra+=("$1")
                        shift
                fi
        done

vmsync_common_args "$iodepth_override"
        local args=("${VMSYNC_ARGS[@]}" -prometheus-textfile "$prom_file" "${extra[@]}")
        log "-> $scenario/$phase"
        log "   $VMSYNC_BIN ${args[*]}"

        if [ "$DRY_RUN" = yes ]; then
                RUN_RC=0
                RUN_WALL_SECONDS=0
                results_row "$CSV" "$scenario" "$phase" DRYRUN 0 "" "" "" "" "dry run -- not executed"
                return 0
        fi

        local start end
        start="$(now_epoch)"
        set +e
        "$VMSYNC_BIN" "${args[@]}" >"$log_file" 2>&1
        RUN_RC=$?
        set -e
        end="$(now_epoch)"
        RUN_WALL_SECONDS="$(elapsed_seconds "$start" "$end")"


        if [ "$INTERRUPTED" = yes ]; then
                warn "interrupted (Ctrl+C/SIGTERM) during $scenario/$phase -- stopping the whole run now rather than queuing further combinations"
                results_row "$CSV" "$scenario" "$phase" "$RUN_RC" "$RUN_WALL_SECONDS" "" "" "" "" "INTERRUPTED (Ctrl+C/SIGTERM)"
                generate_report
                exit 130
        fi

        local transferred compressed disk_bytes mode
        transferred="$(prom_sum "$prom_file" vmsync_transferred_bytes)"
        compressed="$(prom_sum "$prom_file" vmsync_compressed_transferred_bytes)"
        disk_bytes="$(prom_sum "$prom_file" vmsync_disk_size_bytes)"
        mode="unknown"
        if grep -q 'starting full pull backup' "$log_file" 2>/dev/null; then
                mode="full"
        elif grep -q 'starting incremental pull backup' "$log_file" 2>/dev/null; then
                mode="incremental"
        fi

        log "   exit=$RUN_RC wall=${RUN_WALL_SECONDS}s mode=$mode transferred=${transferred}B"
        results_row "$CSV" "$scenario" "$phase" "$RUN_RC" "$RUN_WALL_SECONDS" "$transferred" "$compressed" "$disk_bytes" "$mode" ""
}

# BENCH_SYNC_EXTRA is the transport flags every stage EXCEPT the matrix adds
# to its syncs, split from BENCH_SYNC_ARGS in bench.conf. Default: -compress.
#
# Stage 1 is the one stage measuring transport, so it must choose its own and
# is deliberately left calling run_vmsync directly. Every other stage copies
# a disk only so there is something real to tamper with, reinit, snapshot,
# promote or fence -- the transport is incidental, and the fastest way across
# the wire is simply the least waiting. On a link that is the bottleneck (a
# saturated 1GbE reads as roughly 110 MB/s in results.csv) that is most of
# their runtime, and Stage 6 alone does three full copies.
#
# Nothing about this changes what those stages test. vmsync's own port
# allocator handles "whichever combination of -compress/-netbuffer/-verify is
# active" by design, reserving 4N target ports when both are on, so the
# verify modes compose with the bridge rather than working around it. Stage 3
# already passed -compress unconditionally before this existed.
#
# Set BENCH_SYNC_ARGS="" to turn it off -- which is no longer enough on its
# own. -compress needs vmsync-bridge-helper on the TARGET host (and on the
# source too, when SOURCE_URI is an ssh one), but so does the pre-commit
# integrity check, which is on by default: without the helper, dropping
# -compress leaves every baseline refused instead of failed. The pair that
# actually runs helperless is BENCH_SYNC_ARGS="-no-checksum".
read -ra BENCH_SYNC_EXTRA <<<"${BENCH_SYNC_ARGS--compress}"

# bench_sync SCENARIO PHASE ARGS... -- run_vmsync plus those shared flags.
#
# A wrapper rather than appending at each call site: the empty case has to be
# handled explicitly, because "${arr[@]}" on an empty array is an unbound
# variable under `set -u` on bash before 4.4.
bench_sync() {
	local scenario="$1" phase="$2"
	shift 2
	if [ ${#BENCH_SYNC_EXTRA[@]} -gt 0 ]; then
		run_vmsync "$scenario" "$phase" "$@" "${BENCH_SYNC_EXTRA[@]}"
	else
		run_vmsync "$scenario" "$phase" "$@"
	fi
}

# bench_sync_ok -> 0 when the vmsync run bench_sync just made succeeded.
#
# bench_sync cannot answer this itself, and that is why this exists: run_vmsync
# ends on results_row, so its exit status is results_row's, not vmsync's. Every
# `bench_sync ... || { ... }` in this file was therefore DEAD -- a stage whose
# baseline sync failed carried straight on and measured the damage, and a
# `|| fo_ok=1` guard reported a failed sync as a passing check. Observed on
# 2026-10-06: stage 19's baseline exited 1 and the stage proceeded to its
# rebuild as though nothing had happened.
#
# Deliberately NOT fixed by giving run_vmsync `return $RUN_RC`. Over a hundred
# call sites invoke bench_sync bare, many of them for runs that are EXPECTED to
# fail (a reinit over a running target, an under-floor duration), and under
# `set -euo pipefail` a non-zero return there would abort the whole stage. This
# keeps the terse `||` shape the call sites already read well as, and leaves
# every bare call behaving exactly as before.
bench_sync_ok() { [ "${RUN_RC:-0}" = 0 ]; }

# bench_sync_hint names the likely cause when one of those syncs fails, since
# the flags it adds are also the one extra thing that has to be installed on
# the target.
# bench_sync_hint -- what to suspect when a stage's baseline sync fails.
#
# Two causes, and the order matters. A run that vmsync REFUSED at preflight
# ends in well under a second having copied nothing, and is not a transport
# problem at all: a recorded verify_state (stage 14's feature -- a plain
# -reinit is refused too, by design), a replication_role, or an out-of-band
# write on the replica will each do it. Blaming BENCH_SYNC_ARGS for those
# sends the reader after -compress and pkg/nbdsync for a vmsync that is
# working exactly as designed, so the refusal is named first and by its
# signature.
bench_sync_hint() {
	printf ' -- if that run ended in under a second having transferred nothing, vmsync REFUSED it at preflight rather than failing: check its log for a recorded verify_state (cleared only by -verify-failure-reinit or -force-clean), a replication_role, or an out-of-band-write refusal'
	if [ ${#BENCH_SYNC_EXTRA[@]} -gt 0 ]; then
		printf '. Otherwise, this stage adds "%s" to every sync (BENCH_SYNC_ARGS in %s); -compress needs vmsync-bridge-helper on %s, and so does the default-on integrity check, so a host without it needs BENCH_SYNC_ARGS="-no-checksum" rather than BENCH_SYNC_ARGS=""' \
			"${BENCH_SYNC_EXTRA[*]}" "$CONF" "$TARGET_HOST"
	fi
}

# load_axes parses scenarios.conf's [compress]/[netbuffer]/[use_ssh]/
# [iodepth] sections into the matching *_OPTS global arrays -- one value
# per line within each section, blank lines and whole-line "#" comments
# ignored. stage_matrix cross-multiplies these into the full Stage 1
# matrix; see scenarios.conf's own header comment for the exact format.
load_axes() {
        COMPRESS_OPTS=()
        NETBUFFER_OPTS=()
        USE_SSH_OPTS=()
        IODEPTH_OPTS=()
        local section="" line
        while read -r line || [ -n "$line" ]; do
                [[ -z "$line" || "$line" == \#* ]] && continue
                if [[ "$line" =~ ^\[([a-z_]+)\]$ ]]; then
                        section="${BASH_REMATCH[1]}"
                        continue
                fi
                case "$section" in
                compress) COMPRESS_OPTS+=("$line") ;;
                netbuffer) NETBUFFER_OPTS+=("$line") ;;
                use_ssh) USE_SSH_OPTS+=("$line") ;;
                iodepth) IODEPTH_OPTS+=("$line") ;;
                "") die "$SCENARIOS: value '$line' appears before any [section] header" ;;
                *) die "$SCENARIOS: unknown section [$section]" ;;
                esac
        done <"$SCENARIOS"
        [ ${#COMPRESS_OPTS[@]} -gt 0 ] || die "$SCENARIOS: [compress] section is empty"
        [ ${#NETBUFFER_OPTS[@]} -gt 0 ] || die "$SCENARIOS: [netbuffer] section is empty"
        [ ${#USE_SSH_OPTS[@]} -gt 0 ] || die "$SCENARIOS: [use_ssh] section is empty"
        [ ${#IODEPTH_OPTS[@]} -gt 0 ] || die "$SCENARIOS: [iodepth] section is empty"
        return 0
}

# is_noop_combo COMPRESS NETBUFFER USE_SSH -> true when this combination
# cannot be run: vmsync REFUSES -use-ssh without -compress or -netbuffer
# (cmd/vmsync/helperrefusal.go, useSSHWithoutBridgeRefusal), because there is
# no bridged connection for it to tunnel.
#
# The name predates the refusal and is kept: until 2026-11-05 the combination
# was permitted and silently ignored, so the cell was a wasted duplicate of
# the use_ssh=no run rather than an error. Either way it is skipped; what
# changed is that running it now fails the stage instead of wasting a copy.
is_noop_combo() {
        [ "$1" = off ] && [ "$2" = off ] && [ "$3" = yes ]
}

# build_scenario_name COMPRESS NETBUFFER USE_SSH IODEPTH -> sets the global
# SCEN_NAME to a filesystem/log-safe name identifying this combination.
# Populates a global instead of the more usual "print and capture via
# $(...)" -- that command substitution forks a subshell on every single
# call regardless of what's inside it, and on a platform where process
# creation is heavy that dominates runtime once this runs hundreds of
# times (one call per Stage 1 combination) -- same reasoning as
# build_scenario_args's own SCEN_ARGS global just below.
build_scenario_name() {
        local compress="$1" netbuf="$2" use_ssh="$3" iodepth="$4"
        local c_part nb_part
        if [ "$compress" = off ]; then
                c_part="c-off"
        else
                c_part="c-${compress/:/-}" # "s2:better" -> "s2-better"
        fi
        if [ "$netbuf" = off ]; then
                nb_part="nb-off"
        else
                nb_part="nb-${netbuf//,/-}" # "128k,1G" -> "128k-1G"
        fi
        SCEN_NAME="${c_part}_${nb_part}_ssh-${use_ssh}_iod-${iodepth}"
        return 0
}

# build_scenario_args COMPRESS NETBUFFER USE_SSH IODEPTH -> populates the
# global array SCEN_ARGS with the vmsync flags for this combination.
build_scenario_args() {
        local compress="$1" netbuf="$2" use_ssh="$3" iodepth="$4"
        # -no-checksum on EVERY cell of the transport matrix, deliberately.
        #
        # The pre-commit integrity check is on by default whenever a matching
        # vmsync-bridge-helper is on the target -- which, on any host this
        # matrix can run on, is always, since the compressed cells require
        # that same binary. Left enabled it would add a qemu-nbd start, a
        # local read of every written byte on the target, a hash and a stop to
        # each of this stage's 1170 invocations. That does two unwanted
        # things: it inflates a -reinit cell by roughly a disk-sized target
        # read, and it mixes the cost of an integrity check into numbers whose
        # entire purpose is comparing TRANSPORT settings against each other
        # and against previous runs of this same matrix.
        #
        # The check gets its own stage (--stages checksum) where its cost and
        # its behaviour are what is being measured, rather than noise on top
        # of something else.
        SCEN_ARGS=(-io-depth "$iodepth" -no-checksum)
        if [ "$compress" != off ]; then
                local algo="${compress%%:*}" level="${compress#*:}"
                SCEN_ARGS+=("-compress=$algo" "-compress-level=$level")
        fi
        [ "$netbuf" != off ] && SCEN_ARGS+=("-netbuffer=$netbuf")
        [ "$use_ssh" = yes ] && SCEN_ARGS+=(-use-ssh)
        return 0
}

# --- Stage 1: transport matrix ----------------------------------------------

stage_matrix() {
        load_axes

        # Counted in a first, throwaway pass purely so the log/progress
        # messages below can say "3 of 214" instead of leaving you guessing how
        # much of a genuinely large matrix is left.
        local compress netbuf use_ssh iodepth total=0 skipped=0
        for compress in "${COMPRESS_OPTS[@]}"; do
                for netbuf in "${NETBUFFER_OPTS[@]}"; do
                        for use_ssh in "${USE_SSH_OPTS[@]}"; do
                                for iodepth in "${IODEPTH_OPTS[@]}"; do
                                        if is_noop_combo "$compress" "$netbuf" "$use_ssh"; then
                                                skipped=$((skipped + 1))
                                        else
                                                total=$((total + 1))
                                        fi
                                done
                        done
                done
        done

        log "=== Stage 1: transport matrix (full + incremental sync, timed) ==="
        log "$total combinations queued ($((total * 2)) vmsync invocations total), $skipped skipped as unrunnable (compress=off + netbuffer=off + use-ssh=yes: vmsync refuses -use-ssh with no bridge to tunnel)"

        local n=0 name
        for compress in "${COMPRESS_OPTS[@]}"; do
                for netbuf in "${NETBUFFER_OPTS[@]}"; do
                        for use_ssh in "${USE_SSH_OPTS[@]}"; do
                                for iodepth in "${IODEPTH_OPTS[@]}"; do
                                        is_noop_combo "$compress" "$netbuf" "$use_ssh" && continue

                                        build_scenario_name "$compress" "$netbuf" "$use_ssh" "$iodepth"
                                        name="$SCEN_NAME"
                                        if [ -n "$ONLY_PATTERN" ]; then
                                                # shellcheck disable=SC2053 # intentional glob match, not literal.
                                                [[ "$name" == $ONLY_PATTERN ]] || continue
                                        fi
                                        n=$((n + 1))

                                        build_scenario_args "$compress" "$netbuf" "$use_ssh" "$iodepth"
                                        log "--- [$n/$total] scenario: $name (compress=$compress netbuffer=$netbuf use_ssh=$use_ssh iodepth=$iodepth) ---"

                                        if [ "$DRY_RUN" != yes ]; then
                                                # Still fatal here, unlike every other stage. This
                                                # runs first and preflight checked the same thing
                                                # moments ago, so reaching it means the target
                                                # changed state mid-run -- and almost nothing has
                                                # been recorded yet, so there is no report worth
                                                # preserving by continuing.
                                                require_dom_shutoff_or_absent "$TARGET_URI" "$TARGET_DOMAIN" "target"
                                        fi

                                        # -reinit establishes a clean, fully-timed full-sync
                                        # baseline for this combination (deletes any prior
                                        # target replica first -- see DefineDomain/reinit's own
                                        # undefine-then-resync behavior in cmd/vmsync/main.go).
                                        run_vmsync "$name" full -reinit "${SCEN_ARGS[@]}"
                                        if [ "$RUN_RC" != 0 ] && [ "$DRY_RUN" != yes ]; then
                                                warn "full sync failed for scenario '$name' (see $RUN_LOG) -- skipping its incremental step"
                                                continue
                                        fi

                                        # Immediately follow with a plain incremental sync
                                        # under the SAME settings. This deliberately uses
                                        # whatever real drift has accumulated on the source
                                        # since the full sync above rather than fabricating
                                        # synthetic writes -- see README.md's "What this does
                                        # and does not control" section.
                                        run_vmsync "$name" incremental "${SCEN_ARGS[@]}"
                                done
                        done
                done
        done
        return 0
}

# --- tampering ---------------------------------------------------------------

# TAMPER_SEQ counts draws, so each tamper in a run gets a different one while
# the whole SEQUENCE stays a pure function of TAMPER_SEED.
TAMPER_SEQ=0
TAMPER_OFF=""
TAMPER_LEN=""

# rng_below N -> a deterministic integer in [0, N).
#
# Not $RANDOM and not awk's srand(): neither is reproducible ACROSS hosts or
# implementations, and a randomly-placed corruption that cannot be replayed is
# strictly worse than a fixed one -- a FAIL you cannot re-run is a FAIL you
# cannot investigate. Hashing "seed:counter" is deterministic everywhere
# md5sum exists, which is everywhere this harness already runs. 15 hex digits
# is 60 bits, comfortably inside bash's signed 64-bit arithmetic.
rng_below() {
	local n="$1" hex
	hex="$(printf '%s:%s' "$TAMPER_SEED" "$TAMPER_SEQ" | md5sum | cut -c1-15)"
	printf '%s' "$(((16#$hex) % n))"
}

# target_virtual_size PATH -> the target disk's virtual size in bytes.
#
# Read off the image rather than from a previous run's Prometheus textfile:
# vmsync_disk_size_bytes has one series per disk and prom_sum adds them up, so
# on a multi-disk domain that number is not any single disk's size.
target_virtual_size() {
	local path="$1"
	ssh_host_cmd "$TARGET_HOST" qemu-img info --output=json "'$path'" 2>/dev/null \
		| awk -F'[:,]' '/"virtual-size"/ { gsub(/[^0-9]/, "", $2); print $2; exit }'
}

# draw_tamper VIRTUAL_SIZE -- chooses TAMPER_OFF/TAMPER_LEN. Returns non-zero
# when the configured band cannot hold even the smallest tamper, so the caller
# can SKIP rather than write somewhere it did not intend to.
draw_tamper() {
	local vsize="$1" start end span nlen nslot

	if [ "$TAMPER_MODE" = fixed ]; then
		TAMPER_OFF="$TAMPER_OFFSET"
		TAMPER_LEN="$TAMPER_LENGTH"
		[ $((TAMPER_OFF + TAMPER_LEN)) -le "$vsize" ] || return 1
		return 0
	fi

	TAMPER_SEQ=$((TAMPER_SEQ + 1))

	end="$TAMPER_BAND_END"
	if [ "$end" -eq 0 ] || [ "$end" -gt "$vsize" ]; then end="$vsize"; fi
	start=$(((TAMPER_BAND_START + TAMPER_ALIGN - 1) / TAMPER_ALIGN * TAMPER_ALIGN))
	span=$((end - start))
	[ "$span" -ge "$((TAMPER_LENGTH_MIN + TAMPER_ALIGN))" ] || return 1

	# Length FIRST, then a slot that fits it. Drawing the offset first and
	# clamping the length is how a draw near the end of the band collapses to
	# length 0 -- a qemu-io write of nothing, which succeeds, changes nothing,
	# and is then scored as "verify failed to detect it".
	nlen=$(((TAMPER_LENGTH_MAX - TAMPER_LENGTH_MIN) / TAMPER_ALIGN + 1))
	TAMPER_LEN=$((TAMPER_LENGTH_MIN + $(rng_below "$nlen") * TAMPER_ALIGN))
	TAMPER_SEQ=$((TAMPER_SEQ + 1))
	nslot=$(((span - TAMPER_LEN) / TAMPER_ALIGN + 1))
	[ "$nslot" -ge 1 ] || return 1
	TAMPER_OFF=$((start + $(rng_below "$nslot") * TAMPER_ALIGN))

	[ $((TAMPER_OFF + TAMPER_LEN)) -le "$vsize" ] || return 1
	return 0
}

# tamper_target PATH PRESERVE_MTIME -- corrupts the target replica in place.
#
# PRESERVE_MTIME decides which of two DIFFERENT protections is under test, and
# it is not a way of getting around either.
#
# vmsync refuses an incremental sync when the target file's mtime is newer than
# the last recorded sync (cmd/vmsync/main.go, "Target file on system is newer"),
# and that check fires long before any compare -- before the checkpoint, let
# alone -verify. It catches one specific thing: somebody wrote to the replica
# THROUGH THE FILESYSTEM since the last sync.
#
# -verify exists for the threat that check structurally cannot see: contents
# that diverged with nothing visible at the filesystem layer -- a bad sector, a
# silent write error, a scrub miscompare, a bug in vmsync's own copy path. Bit
# rot does not touch mtime. So a tamper that leaves mtime alone tests the mtime
# guard, and ONLY a tamper that restores it can reach, and therefore test, the
# compare. Both are worth testing, which is why this harness does both,
# separately and under their own names.
tamper_target() {
	local path="$1" preserve="$2" mtime=""

	if [ "$preserve" = yes ]; then
		mtime="$(ssh_host_cmd "$TARGET_HOST" stat -c %Y "'$path'")" \
			|| { warn "could not read the mtime of $path on $TARGET_HOST before tampering -- refusing to corrupt a file whose state cannot be restored"; return 1; }
	fi

	ssh_host_cmd "$TARGET_HOST" qemu-io -f qcow2 \
		-c "'write -P ${TAMPER_PATTERN} ${TAMPER_OFF} ${TAMPER_LEN}'" "'${path}'" \
		|| { warn "failed to inject test corruption into $path on $TARGET_HOST -- refusing to continue this sub-test"; return 1; }

	# Read it back. A qemu-io write that reports success but lands somewhere
	# else, or gets swallowed, would otherwise turn into "verify missed it".
	ssh_host_cmd "$TARGET_HOST" qemu-io -r -f qcow2 \
		-c "'read -P ${TAMPER_PATTERN} ${TAMPER_OFF} ${TAMPER_LEN}'" "'${path}'" >/dev/null \
		|| { warn "the test corruption did not read back from $path at offset $TAMPER_OFF length $TAMPER_LEN -- the tamper did not take, so nothing below would be testing what it claims"; return 1; }

	if [ "$preserve" = yes ]; then
		# touch -d @N sets nanoseconds to zero, so the restored stamp is at
		# worst marginally OLDER than the original -- never newer, and the
		# original passed the guard on the previous run by construction.
		ssh_host_cmd "$TARGET_HOST" touch -d "@$mtime" "'$path'" \
			|| { warn "could not restore the mtime of $path on $TARGET_HOST -- the sync below would fail at vmsync's mtime guard instead of reaching -verify, and would be scored as if it had verified"; return 1; }
	fi
}

# verify_outcome PROMFILE -> RAN_MISMATCH | RAN_CLEAN | NOT_RUN
#
# The reason this exists rather than reading vmsync's exit code: a -verify run
# that dies BEFORE its compare also exits non-zero, and scoring that as
# "mismatch detected" is how this stage reported PASS for years while never
# once exercising -verify. vmsync emits vmsync_verification_state only for a
# run that actually reached the compare, so its presence answers "did this test
# test anything" and its value answers "what did it find".
verify_outcome() {
	local prom="$1"
	if ! prom_has "$prom" vmsync_verification_state; then
		printf 'NOT_RUN'
		return 0
	fi
	if [ "$(prom_first "$prom" vmsync_verification_state)" = 0 ]; then
		printf 'RAN_CLEAN'
	else
		printf 'RAN_MISMATCH'
	fi
}

# --- Stage 2: verify modes + target-side tampering -------------------------

stage_verify_tamper() {
        log "=== Stage 2: -verify modes with deliberate target-side tampering ==="

        if [ "$DRY_RUN" != yes ]; then
                stage_needs_target_shutoff "$CSV" verify-precondition "stage verify" || return 0
        fi

        # A known-clean baseline under the plain, no-bridge transport -- verify
        # correctness shouldn't depend on which transport carried the
        # preceding sync, and holding it fixed makes the three modes below
        # directly comparable to each other.
        bench_sync verify-baseline full -reinit
        if [ "$RUN_RC" != 0 ] && [ "$DRY_RUN" != yes ]; then
                warn "baseline full sync for verify testing failed (see $RUN_LOG) -- aborting stage 2$(bench_sync_hint)"
                # Recorded on the way out: a stage that returns non-zero
                # without a row leaves its report section with nothing to
                # show while the summary table above it says FAIL.
                results_row "$CSV" verify-precondition stood-down 1 "" "" "" "" "" "FAIL the baseline full sync failed"
                return 1
        fi

        local target_path=""
        if [ "$DRY_RUN" != yes ]; then
                # "|| true": disk_source_path's own failure (e.g. virsh dumpxml
                # erroring under `set -o pipefail`) must fall through to the
                # specific, actionable message below instead of silently killing the
                # script here with no message at all.
                target_path="$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$TAMPER_DISK_DEV")" || true
                [ -n "$target_path" ] || { warn "could not resolve target disk path for dev='$TAMPER_DISK_DEV' via virsh dumpxml -- check TAMPER_DISK_DEV in $CONF"; return 1; }
                log "target disk under test: dev=$TAMPER_DISK_DEV path=$target_path (on $TARGET_HOST)"
        fi

        local vsize=0
        if [ "$DRY_RUN" != yes ]; then
                vsize="$(target_virtual_size "$target_path")" || true
                [ -n "$vsize" ] && [ "$vsize" -gt 0 ] 2>/dev/null \
                        || { warn "could not read the virtual size of $target_path on $TARGET_HOST via qemu-img info -- needed to keep a tamper inside the disk"; return 1; }
                log "target disk virtual size: $vsize bytes"
        fi

        # Sub-test A: the mtime guard. Tamper and leave the mtime alone, so
        # vmsync sees a replica that was written to through the filesystem since
        # the last sync and must refuse the incremental sync outright.
        #
        # This is what stage 2 has in fact been testing all along, unlabelled:
        # the guard fires before the compare, and its non-zero exit was being
        # scored as "-verify detected a mismatch". Naming it makes that coverage
        # real instead of accidental, and leaves the verify sub-tests below free
        # to test what they claim to.
        verify_guard_subtest "$target_path" "$vsize"

        local mode
        for mode in fast full qemu-img; do
                verify_mode_subtest "$target_path" "$vsize" "$mode" "verify-${mode}" tamper
        done

        # The loop above reaches the DIGEST comparator for fast and full,
        # because bench_sync passes -compress and a matching helper on the
        # target turns the digest exchange on. That leaves
        # CompareTCP/CompareTCPCollect -- the byte comparators, which are
        # still exactly what -no-checksum selects and were the only
        # implementation until the digest path existed -- covered by nothing.
        #
        # Two more tampers rather than six: qemu-img shells out to a separate
        # implementation and is unaffected by checksumming either way, so
        # re-running it would cost a tamper cycle to test the same code twice.
        for mode in fast full; do
                verify_mode_subtest "$target_path" "$vsize" "$mode" "verify-${mode}-bytes" tamper -no-checksum
        done

        # Then the two cross-checks. The loops above test each mode on its own
        # tamper at its own random offset, which is broad coverage across runs;
        # these two ask a different question -- whether the modes AGREE, with
        # and without corruption present.
        verify_cross_check_subtest "$target_path" "$vsize"
        verify_clean_oracle_subtest "$target_path"
        return 0
}

# verify_cross_check_subtest PATH VSIZE -- ask all three modes about the SAME
# corruption and require them to agree.
#
# The per-mode loop above already proves each mode detects corruption. It
# cannot prove they agree, because each one gets its own tamper at its own
# random offset -- three separate questions, never the same one twice. This
# asks the question that the skip logic actually turns on:
#
#   fast and full read through nbdsync's own comparator, which SKIPS ranges
#   both sides report as NBD_STATE_ZERO (planCompareChunks). qemu-img does
#   not -- it reads every byte, in a separate implementation vmsync did not
#   write. So qemu-img is the oracle for the skip logic, and it is only an
#   oracle if all three are asked about identical bytes.
#
# A disagreement here is the signal worth having. fast/full clean while
# qemu-img reports a mismatch means the skip ate a real difference -- a
# verify that passes over corruption, which is worse than no verify at all.
#
# It costs two extra full resyncs, which it did not before stage 14's feature
# landed. A -verify that finds a difference now records it on the target
# domain, and that record refuses the next sync -- so the three modes can no
# longer share one tamper. Each is given the same corruption on a healed
# replica instead. See the loop for why re-establishing beats the alternatives:
# there is no way to clear the record without a full recopy, by design.
verify_cross_check_subtest() {
        local path="$1" vsize="$2" mode outcome
        local -a agreed=()

        log "--- verify cross-check: the same corruption, all three modes, expecting all three to agree ---"

        if [ "$DRY_RUN" != yes ]; then
                stage_needs_target_shutoff "$CSV" verify-cross "verify-cross" || return 0
                if ! draw_tamper "$vsize"; then
                        warn "SKIP verify-cross: the configured tamper band does not fit inside a ${vsize}-byte disk"
                        results_row "$CSV" verify-cross tamper "" "" "" "" "" "" "SKIP tamper band does not fit the disk"
                        return 0
                fi
                log "   corrupting at offset $TAMPER_OFF length $TAMPER_LEN (seed $TAMPER_SEED)"
                if ! tamper_target "$path" yes; then
                        results_row "$CSV" verify-cross tamper "" "" "" "" "" "" "SKIP the tamper could not be applied"
                        heal_target verify-cross heal "$path"
                        return 0
                fi
        fi

        # Every mode must see the SAME bytes, and stage 14's feature makes
        # that cost a heal-and-re-tamper between them rather than nothing at
        # all.
        #
        # Tampering once and running all three modes against it is not enough,
        # even though the tamper itself survives: the FINDING survives too. A
        # -verify that ran and found a difference records verify_state=failed
        # on the target domain, and a domain carrying that record refuses the
        # next sync outright. Modes two and three would be refused at
        # preflight in ~0.3s with mode=unknown, never reaching a compare, and
        # the agreement check below would read that as the skip logic dropping
        # real differences -- pointing at pkg/nbdsync for vmsync working as
        # designed.
        #
        # Re-establishing the state is the honest fix: heal (a -force-clean
        # full resync, which is also what clears the record) and re-apply the
        # tamper at the SAME offset, since draw_tamper ran once above and
        # TAMPER_OFF/TAMPER_LEN have not moved since. Each mode then gets a
        # byte-identical replica and a clean record, which is what this
        # cross-check is meant to compare.
        local tampered_once=no
        for mode in fast full qemu-img; do
                if [ "$DRY_RUN" != yes ] && [ "$tampered_once" = yes ]; then
                        heal_target verify-cross "${mode}-heal" "$path"
                        log "   re-corrupting at offset $TAMPER_OFF length $TAMPER_LEN (the same bytes the previous mode saw)"
                        if ! tamper_target "$path" yes; then
                                warn "SKIP verify-cross/$mode: the tamper could not be re-applied after healing, so this mode would compare a CLEAN replica and be scored as having missed a corruption that was never there"
                                results_row "$CSV" verify-cross "${mode}-result" "" "" "" "" "" "" "SKIP tamper could not be re-applied"
                                continue
                        fi
                fi
                tampered_once=yes
                bench_sync verify-cross "$mode" "-verify=$mode"
                if [ "$DRY_RUN" = yes ]; then
                        results_row "$CSV" verify-cross "${mode}-result" DRYRUN "" "" "" "" "" "SKIP dry run"
                        continue
                fi
                outcome="$(verify_outcome "$RUN_PROM")"
                agreed+=("$mode=$outcome")
                case "$outcome" in
                RAN_MISMATCH)
                        log "   PASS: -verify=$mode reported a mismatch"
                        results_row "$CSV" verify-cross "${mode}-result" 0 "" "" "" "" "" "PASS mismatch detected"
                        ;;
                RAN_CLEAN)
                        warn "FAIL: -verify=$mode found NOTHING at offset $TAMPER_OFF length $TAMPER_LEN (reproduce with TAMPER_SEED=$TAMPER_SEED). See $RUN_LOG"
                        results_row "$CSV" verify-cross "${mode}-result" 1 "" "" "" "" "" "FAIL mismatch NOT detected"
                        ;;
                *)
                        warn "FAIL: -verify=$mode never reached its compare, so nothing was verified (exit=$RUN_RC). See $RUN_LOG"
                        results_row "$CSV" verify-cross "${mode}-result" 1 "" "" "" "" "" "FAIL verification never ran"
                        ;;
                esac
        done

        if [ "$DRY_RUN" != yes ]; then
                # The cross-check itself, stated as its own assertion so the
                # report says "the modes disagreed" rather than leaving somebody
                # to notice it across three rows.
                local first="" disagree=0 entry
                for entry in "${agreed[@]}"; do
                        [ -z "$first" ] && first="${entry#*=}"
                        [ "${entry#*=}" = "$first" ] || disagree=1
                done
                if [ "$disagree" = 0 ] && [ -n "$first" ]; then
                        log "   PASS: all three modes agree (${agreed[*]})"
                        results_row "$CSV" verify-cross agreement 0 "" "" "" "" "" "PASS all modes agree: ${agreed[*]}"
                elif printf '%s\n' "${agreed[@]}" | grep_q '=NOT_RUN$'; then
                        # A mode that never compared has no opinion, so this is
                        # not a disagreement about bytes and must not be
                        # reported as one. Said separately because the old
                        # message blamed the skip logic for it, which cost real
                        # time chasing pkg/nbdsync over a run that was refused
                        # before it read anything.
                        warn "FAIL: the cross-check could not be performed -- at least one mode never reached its compare (${agreed[*]}), so the modes were never asked the same question. This says nothing about the skip logic. Check those runs' logs for why they ended early: a refusal at preflight (a recorded verify_state, a role, an out-of-band write) ends a run in well under a second with mode=unknown. Reproduce with TAMPER_SEED=$TAMPER_SEED"
                        results_row "$CSV" verify-cross agreement 1 "" "" "" "" "" "FAIL cross-check not performed: ${agreed[*]}"
                else
                        warn "FAIL: the verify modes DISAGREED about the same corrupted replica (${agreed[*]}). All three ran, so this is a real difference of opinion about identical bytes. qemu-img reads every byte in a separate implementation; fast and full skip ranges both sides report as zero. If qemu-img saw the corruption and they did not, that skip logic (planCompareChunks in pkg/nbdsync) is dropping real differences. Reproduce with TAMPER_SEED=$TAMPER_SEED"
                        results_row "$CSV" verify-cross agreement 1 "" "" "" "" "" "FAIL modes disagree: ${agreed[*]}"
                fi
        fi

        heal_target verify-cross heal "$path"
}

# verify_clean_oracle_subtest PATH -- after the heal, confirm an INDEPENDENT
# full-image comparison also calls the replica clean.
#
# The cross-check above proves the modes agree when there IS corruption. This
# proves they agree when there is not: a freshly reinit'd replica compared
# byte-for-byte by qemu-img, which reads everything and shares no code with
# nbdsync's comparator.
#
# What it catches that nothing else does: a copy path that produces a subtly
# wrong replica in a region vmsync's own verify happens to skip. Both halves
# of vmsync could then agree the replica is fine while it is not, and only an
# outside reader would notice.
verify_clean_oracle_subtest() {
        local path="$1" outcome

        log "--- verify clean-oracle: independent qemu-img comparison of the healed replica ---"

        bench_sync verify-oracle clean "-verify=qemu-img"

        if [ "$DRY_RUN" = yes ]; then
                results_row "$CSV" verify-oracle clean-result DRYRUN "" "" "" "" "" "SKIP dry run"
                return 0
        fi

        outcome="$(verify_outcome "$RUN_PROM")"
        case "$outcome" in
        RAN_CLEAN)
                log "   PASS: an independent full-image comparison agrees the replica is intact"
                results_row "$CSV" verify-oracle clean-result 0 "" "" "" "" "" "PASS independent compare clean"
                ;;
        RAN_MISMATCH)
                warn "FAIL: qemu-img found differences in a replica that was just fully resynced and that vmsync's own verify passed. Either the copy path is producing a wrong replica, or nbdsync's comparator is missing it. Inspect $path by hand. See $RUN_LOG"
                results_row "$CSV" verify-oracle clean-result 1 "" "" "" "" "" "FAIL independent compare found differences"
                ;;
        *)
                warn "FAIL: the independent comparison never reached its compare (exit=$RUN_RC), so the replica is unconfirmed. See $RUN_LOG"
                results_row "$CSV" verify-oracle clean-result 1 "" "" "" "" "" "FAIL oracle verification never ran"
                ;;
        esac
}

# verify_guard_subtest PATH VSIZE -- asserts the mtime guard refuses a target
# that was written to behind vmsync's back.
verify_guard_subtest() {
        local path="$1" vsize="$2"

        log "--- verify-guard: tampering WITHOUT restoring mtime, expecting vmsync to refuse the sync ---"

        if [ "$DRY_RUN" != yes ]; then
                stage_needs_target_shutoff "$CSV" verify-guard "verify-guard" || return 0
                if ! draw_tamper "$vsize"; then
                        warn "SKIP verify-guard: the configured tamper band does not fit inside a ${vsize}-byte disk -- lower TAMPER_BAND_START or TAMPER_LENGTH_MIN in $CONF"
                        results_row "$CSV" verify-guard tamper-result "" "" "" "" "" "" "SKIP tamper band does not fit the disk"
                        return 0
                fi
                log "   corrupting at offset $TAMPER_OFF length $TAMPER_LEN (seed $TAMPER_SEED)"
                # Healed on the way out even though the tamper failed: it can
                # fail AFTER the corruption landed (the mtime restore is the
                # last step), and standing down without healing would leave the
                # next sub-test measuring this one's damage.
                if ! tamper_target "$path" no; then
                        results_row "$CSV" verify-guard tamper-result "" "" "" "" "" "" "SKIP the tamper could not be applied"
                        heal_target verify-guard tamper-heal "$path"
                        return 0
                fi
        fi

        bench_sync verify-guard tamper

        if [ "$DRY_RUN" = yes ]; then
                results_row "$CSV" verify-guard tamper-result DRYRUN "" "" "" "" "" "SKIP dry run"
        elif [ "$RUN_RC" = 0 ]; then
                warn "FAIL: vmsync accepted an incremental sync into a target whose disk had been modified since the last sync -- the mtime guard did not fire. See $RUN_LOG"
                results_row "$CSV" verify-guard tamper-result 1 "" "" "" "" "" "FAIL mtime guard did not fire"
        # Matched on vmsync's own wording, so it breaks when that wording
        # changes -- which it did: adding -timestamp-tolerance-sec rewrote this
        # error and left the old phrase matching nothing, so a guard that fired
        # exactly as intended was reported as "something else went wrong
        # first". The phrase below is the semantic core rather than the whole
        # sentence, to survive the next rewording of the surrounding prose.
        elif grep -q "newer than the last sync timestamp" "$RUN_LOG" 2>/dev/null; then
                log "   PASS: the mtime guard refused the sync"
                results_row "$CSV" verify-guard tamper-result 0 "" "" "" "" "" "PASS mtime guard refused the sync"
        else
                warn "FAIL: the sync failed, but not at the mtime guard -- something else went wrong first: $(log_reason "$RUN_LOG")"
                results_row "$CSV" verify-guard tamper-result 1 "" "" "" "" "" "FAIL failed for some other reason"
        fi

        heal_target verify-guard tamper-heal "$path"
}

# verify_skip_checks SCENARIO PHASE MODE -- grades the allocation-aware plan
# from the verify this subtest just ran.
#
# WHY TWO CHECKS RATHER THAN ONE. The obvious assertion is "skipped_bytes > 0",
# and it is wrong: a replica whose disks are fully allocated has nothing that
# reads as zeros on both sides, so a CORRECT vmsync skips nothing and the stage
# would go permanently red on that pair. Stage 22 already carries the lesson --
# "a stage whose verdict is always red is one nobody reads" -- so the property
# that must hold on every run is separated from the one that only holds when
# the disks happen to be sparse.
#
# CHECK ONE grades whether the allocation map was AVAILABLE, which is
# indifferent to how sparse anything is. It is also the exact regression guard
# for the bug this exists for: when the meta context is never requested the
# server never grants it, so vmsync's own availability check fires and says so.
# Every pre-fix verify would have tripped this.
#
# CHECK TWO grades whether the map was USED, and only when this VM gives it
# something to grade. Sparse disks -> PASS with the figures; nothing skippable
# -> SKIP, measured rather than failed, the same way stage 22 reports a
# platform fact it cannot grade.
#
# Read from the prometheus textfile rather than the log, so this exercises the
# vmsync_verify_*_bytes series as well as the behaviour behind it -- a gauge
# nobody reads is a gauge that can silently stop being emitted.
#
# NOT asserted here, deliberately: that skipped+hashed equals
# vmsync_disk_size_bytes. Those two are different measurements -- the gauges
# count the NBD export, the disk-size series comes from qemu-img, and a real
# run has shown them differing by a gibibyte on the same disk. An invariant
# that fires on a healthy pair is worse than no invariant; the exact arithmetic
# is pinned in pkg/nbdsync's own tests, where the numbers come from one source.
verify_skip_checks() {
        local scenario="$1" phase="$2" mode="$3" planned="${4:-yes}"
        local label="the verify had an allocation map to work from"
        local used="the zero-skip pruned the comparison plan"
        local skipped hashed total

        # qemu-img has no plan to prune: it shells out to a separate
        # implementation that reads every byte on both sides, so neither gauge
        # describes anything there. Nothing to grade -- but recorded as not
        # applicable rather than left out, so the stage's arithmetic still adds
        # up to the number of checks the stage contains.
        if [ "$mode" = qemu-img ]; then
                ungraded_row "$scenario" "$label" "N/A" "qemu-img reads every byte through a separate implementation and reports no allocation map"
                ungraded_row "$scenario" "$used" "N/A" "qemu-img has no comparison plan to prune"
                return 0
        fi

        if grep -qE 'does not report base:allocation|could not ask this side whether it reports an allocation map' "$RUN_LOG" 2>/dev/null; then
                fo_check "$scenario" "$label" 1 "vmsync said a side would not report base:allocation, so the whole disk was hashed -- see $RUN_LOG"
                return 0
        fi
        fo_check "$scenario" "$label" 0

        # AFTER the check above, never before it, and that ordering is the
        # whole point of this early-out.
        #
        # The check above is log-based and applies to BOTH comparators -- it
        # asks whether vmsync got an allocation map at all -- and covering
        # the byte comparator's own negotiation of base:allocation is exactly
        # why this function is called for verify-fast-bytes as well as
        # verify-fast. Returning before it, which is the obvious way to write
        # this, would silently delete that coverage and leave the suite
        # looking tidier for it.
        #
        # What follows is gauge-based and the byte comparator emits no
        # gauges, so grading it there reported "no comparison plan was
        # recorded for this run" on a verify that ran perfectly well and
        # found its corruption. The message blamed a compare that had failed
        # ahead of the plan; nothing had failed. A SKIP whose stated cause
        # did not happen is worse than no row, because somebody reads it.
        if [ "$planned" != yes ]; then
                ungraded_row "$scenario" "$used" "N/A" "-no-checksum puts -verify on the byte comparator, which plans internally and reports no figures"
                return 0
        fi

        skipped="$(prom_sum "$RUN_PROM" vmsync_verify_skipped_bytes)"
        hashed="$(prom_sum "$RUN_PROM" vmsync_verify_hashed_bytes)"
        total=$((skipped + hashed))
        if [ "$total" -eq 0 ]; then
                # The series are emitted for any run that verified, so both being
                # absent or zero here means no plan was ever built -- the compare
                # failed ahead of it, which the outcome check above already graded.
                results_row "$CSV" "$scenario" "${used// /_}" SKIP "" "" "" "" "" "SKIP no comparison plan was recorded for this run"
                return 0
        fi

        log "   plan: hashed ${hashed} of ${total} bytes, skipped ${skipped} as zeros on both sides"
        if [ "$skipped" -gt 0 ]; then
                fo_check "$scenario" "$used" 0
        else
                # MEASURED, not graded: whether a replica holds anything that reads
                # as zeros on both sides is a property of the guest's free space and
                # whether it discards, not of vmsync. Check one above already proved
                # the map was consulted.
                log "   nothing on this pair reads as zeros on both sides, so there was nothing to prune -- not a finding"
                results_row "$CSV" "$scenario" "${used// /_}" SKIP "" "" "" "" "" "SKIP nothing reads as zeros on both sides (hashed ${hashed} bytes)"
        fi
}

# verify_mode_subtest PATH VSIZE MODE SCENARIO PHASE [EXTRA_ARGS...] --
# asserts -verify=MODE detects a corruption the mtime guard cannot see.
#
# SCENARIO and PHASE are passed rather than derived because two stages call
# this: stage 2 once per mode, and stage 8 several times per mode. SCENARIO is
# what stage_pattern matches on, and PHASE has to be unique within a run or the
# per-run log and Prometheus files (named ${SCENARIO}.${PHASE}) overwrite each
# other and the failing attempt's evidence is gone.
#
# EXTRA_ARGS exists for exactly one caller: stage 2 passes -no-checksum to
# reach the BYTE comparator. -verify=fast/full now have two implementations
# behind them -- nbdsync's digest exchange when a matching helper is present
# (the default), and CompareTCP/CompareTCPCollect when it is not -- and
# whichever one bench does not ask for is exercised by nothing at all. The
# assertion is identical for both, so the same subtest serves.
verify_mode_subtest() {
        local path="$1" vsize="$2" mode="$3" scenario="$4" phase="$5" outcome
        shift 5
        local -a extra=("$@")

        log "--- verify=$mode: tampering ${path:-<unresolved in --dry-run>} with the mtime preserved ---"

        if [ "$DRY_RUN" != yes ]; then
                stage_needs_target_shutoff "$CSV" "$scenario" "$scenario/$phase" || return 0
                if ! draw_tamper "$vsize"; then
                        warn "SKIP $scenario/$phase: the configured tamper band does not fit inside a ${vsize}-byte disk"
                        results_row "$CSV" "$scenario" "${phase}-result" "" "" "" "" "" "" "SKIP tamper band does not fit the disk"
                        return 0
                fi
                log "   corrupting at offset $TAMPER_OFF length $TAMPER_LEN (seed $TAMPER_SEED)"
                if ! tamper_target "$path" yes; then
                        results_row "$CSV" "$scenario" "${phase}-result" "" "" "" "" "" "" "SKIP the tamper could not be applied"
                        heal_target "$scenario" "${phase}-heal" "$path"
                        return 0
                fi
        fi

        if [ ${#extra[@]} -gt 0 ]; then
                bench_sync "$scenario" "$phase" "-verify=$mode" "${extra[@]}"
        else
                bench_sync "$scenario" "$phase" "-verify=$mode"
        fi

        if [ "$DRY_RUN" = yes ]; then
                results_row "$CSV" "$scenario" "${phase}-result" DRYRUN "" "" "" "" "" "SKIP dry run"
        else
                outcome="$(verify_outcome "$RUN_PROM")"
                case "$outcome" in
                RAN_MISMATCH)
                        log "   PASS: -verify=$mode ran and reported a mismatch"
                        results_row "$CSV" "$scenario" "${phase}-result" 0 "" "" "" "" "" "PASS mismatch detected"
                        ;;
                RAN_CLEAN)
                        warn "FAIL: -verify=$mode ran and found NOTHING after the target was corrupted at offset $TAMPER_OFF length $TAMPER_LEN (reproduce with TAMPER_SEED=$TAMPER_SEED). See $RUN_LOG. This is now unambiguous: no mode discards a mismatch any more -- every mode compares the target against the same frozen source snapshot the copy read from, so a difference cannot be attributed to guest activity. Treat it as a real miss."
                        results_row "$CSV" "$scenario" "${phase}-result" 1 "" "" "" "" "" "FAIL mismatch NOT detected"
                        ;;
                *)
                        warn "FAIL: -verify=$mode never reached its compare -- the run ended before verification ran, so nothing was verified (exit=$RUN_RC). vmsync emits no vmsync_verification_state for such a run. See $RUN_LOG"
                        results_row "$CSV" "$scenario" "${phase}-result" 1 "" "" "" "" "" "FAIL verification never ran"
                        ;;
                esac
        fi

        # One subtest per comparator, not all four. fast and full converge on
        # the same digest code whenever the helper is deployed (which bench_sync
        # makes sure of), and the two -bytes subtests likewise share compareTCP,
        # so grading all four would add rows without adding coverage. These two
        # cover both of the places the meta context has to be negotiated.
        #
        # Before heal_target, which runs a sync of its own and would move
        # RUN_LOG and RUN_PROM off this subtest's run.
        if [ "$DRY_RUN" != yes ]; then
                case "$scenario" in
                verify-fast | verify-fast-bytes)
                        # Whether a PLAN is reportable, which is not the same
                        # question as the mode. -verify uses the digest
                        # comparator only when the checksum helper is enabled
                        # (main.go: `case checksumEnabled && (verifyFull ||
                        # verifyFast)`), and only that comparator fills in the
                        # plan gauges -- the byte comparator plans internally
                        # and hands nothing back. The -bytes subtests pass
                        # -no-checksum precisely to take that other path, so
                        # here `fast` arrives meaning two different things.
                        local planned=yes a
                        for a in "${extra[@]}"; do
                                [ "$a" = -no-checksum ] && planned=no
                        done
                        verify_skip_checks "$scenario" "$phase" "$mode" "$planned"
                        ;;
                esac
        fi

        heal_target "$scenario" "${phase}-heal" "$path"
}

# heal_target SCENARIO PHASE PATH -- undoes a tamper with a full resync.
#
# A full recopy specifically, and unconditionally. An incremental sync would NOT
# fix this: it re-copies only blocks the SOURCE's dirty bitmap says changed, and
# the source never wrote to the offset that was corrupted on the target.
#
# -force-clean rather than a plain -reinit, and that is a consequence of the
# feature stage 14 tests rather than a preference. A -verify that RAN and found
# a difference records verify_state=failed on the target domain, and a domain
# carrying that record REFUSES an ordinary sync and a plain -reinit alike --
# deliberately, because a reinit recopies without proving the result, so
# allowing it would move the replica from "known bad" to "assumed good,
# unverified" while erasing the record that said otherwise. Every tamper
# sub-test above leaves exactly that record behind, so the heal has to be one of
# the two things that gets past it.
#
# -force-clean and not -verify-failure-reinit, of the two: this harness KNOWS it
# corrupted the replica itself, so it is discarding a finding it created rather
# than investigating one, and -verify-failure-reinit would additionally spend a
# full-image compare per heal to re-prove a replica nothing doubts. Against a
# running source it matches -reinit (the chain is rebuilt either way); its
# one extra power that could matter here -- removing the target definition first
# -- does not change the end state. Clearing a shut-down source's bitmaps is NOT
# one of its extra powers, easy as that is to assume: every reinit does
# that, and which route it takes is decided by the source's own state.
#
# Note this means the heal path does not exercise the refusal, so nothing here
# would notice if it broke. That is stage 14's job, which asserts a plain
# -reinit IS refused rather than assuming it.
#
# One of only two die()s inside a stage, and deliberately so. Everywhere
# else a stage returns non-zero so the report still prints, but a heal that
# failed leaves a replica this harness knowingly corrupted: every later stage
# would then measure that damage and report it as a vmsync defect. Losing the
# report is the smaller loss.
heal_target() {
        local scenario="$1" phase="$2" path="$3"
        log "   healing target with a full resync (-force-clean, which also discards the verify_state record the tamper produced)"
        bench_sync "$scenario" "$phase" -force-clean
        if [ "$RUN_RC" != 0 ] && [ "$DRY_RUN" != yes ]; then
                die "heal-after-tamper resync for $scenario/$phase did not succeed (see $RUN_LOG) -- STOP and inspect $path by hand before trusting this target replica or continuing"
        fi
}

# --- guest dirtying (Stage 8) -------------------------------------------------

# Twenty incremental syncs of an idle guest copy nothing: each one takes a
# checkpoint over an empty dirty bitmap, transfers ~0 bytes, and proves only
# that vmsync can do nothing twenty times. To make the chain mean anything the
# guest has to actually write between copies, which means running a command
# INSIDE it -- there is no virsh verb for that, only the QEMU guest agent.

# wait_for_guest_agent [TIMEOUT] -> 0 once the guest agent answers a ping.
#
# `virsh start` returns as soon as libvirt has launched qemu, but the agent
# inside the guest does not exist until that guest has BOOTED -- tens of
# seconds later. Nothing in libvirt's own domain state distinguishes the two:
# `virsh domstate` says "running" the instant qemu is up, so a stage that
# merely checks the domain is running will happily go on to interrogate an
# agent that is still in the guest's bootloader.
#
# That is not hypothetical. Stage 7 shuts the source down to prove the fence
# works and starts it again on its way out, so every later stage that needs
# the guest agent asks a guest that has been booting for about a second.
# Without this wait, stage 8 skips itself with "guest-exec unavailable" in
# every run that includes stage 7 -- reported as a skip, so it looks like a
# configuration problem on the guest rather than the harness not waiting.
#
# guest-ping rather than guest-info: it is the cheapest RPC that proves the
# agent is answering, and it is enabled wherever the agent runs at all.
# Costs nothing when the agent is already up -- the first ping answers -- so
# this is safe to call unconditionally before any guest-agent work.
#
# THIS ONE ONLY ASKS. wait_for_domain_ready (lib/common.sh) is the one that
# ACTS: it takes a URI and a domain, issues whatever verb the current state
# needs, and answers three ways. The difference is load-bearing rather than
# stylistic -- four of this function's six callers (stages 10, 13, 15 and 16)
# have no state check in front of them, so making this a wrapper would hand
# them the power to start the source as a side effect of wanting guest writes.
# A stage that powers on the source without saying so is the harness doing a
# real intervention off the books, which is what PROBE_MAY_STOP_SOURCE gates in
# the other direction. Hence two functions.
wait_for_guest_agent() {
	local timeout="${1:-${GUEST_AGENT_TIMEOUT:-120}}" start=$SECONDS elapsed=0

	# ANSWERED AT ONCE WHEN THE ANSWER CANNOT CHANGE. A domain whose
	# definition carries no org.qemu.guest_agent channel has nothing for an
	# agent to speak over, and a channel cannot appear while the domain runs,
	# so polling one spends the entire budget to learn what a single dumpxml
	# already knows. With six call sites and a 120s default that is up to
	# twelve minutes of a run pinging a socket that does not exist -- and the
	# stage then stands down with exactly the message it would have printed
	# immediately. wait_for_domain_ready keeps the same guard for the same
	# reason (lib/common.sh, its chan check).
	#
	# ONLY a definite "no" short-circuits. domain_agent_channel answers three
	# ways and the third is load-bearing: 2 means the XML could not be read,
	# which is a transport blip that cures itself a poll later and says
	# nothing about the domain. Folding it in here would turn a dropped
	# connection into a permanent verdict about the guest.
	local chan=0
	domain_agent_channel "$SOURCE_URI" "$SOURCE_DOMAIN" || chan=$?
	if [ "$chan" = 1 ]; then
		warn "the guest agent on $SOURCE_DOMAIN cannot answer: its definition has no org.qemu.guest_agent channel, so there is nothing to wait for"
		return 1
	fi

	# Real elapsed time, not a count of sleeps: libvirt blocks its own
	# agent-command call for seconds when nothing answers, so a loop that
	# added up only its sleeps would overrun the timeout it advertises by
	# whatever virsh spent -- exactly in the case this is meant to bound.
	while [ "$elapsed" -lt "$timeout" ]; do
		if virsh_uri "$SOURCE_URI" qemu-agent-command "$SOURCE_DOMAIN" \
			'{"execute":"guest-ping"}' >/dev/null 2>&1; then
			[ "$elapsed" -gt 0 ] && log "   the guest agent on $SOURCE_DOMAIN answered after ${elapsed}s"
			return 0
		fi
		# Announced once, on the first failure, so a guest that is genuinely
		# booting explains the pause instead of looking like a hang.
		[ "$elapsed" -eq 0 ] && log "   waiting up to ${timeout}s for the guest agent on $SOURCE_DOMAIN (it may still be booting)"
		sleep 5
		elapsed=$((SECONDS - start))
	done
	warn "the guest agent on $SOURCE_DOMAIN did not answer within ${timeout}s"
	return 1
}

# guest_exec_available -> true when the agent will accept guest-exec.
#
# Two separate things have to hold, and the first does not imply the second:
# the agent has to be responding at all, and guest-exec must not be blocked.
# RHEL-family packages ship /etc/sysconfig/qemu-ga with guest-exec and
# guest-file-* in BLOCK_RPCS by default, so an agent that happily services
# vmsync's own FSFreeze will still refuse to run dd. guest-info reports each
# command with its own "enabled" flag, which answers both questions at once.
guest_exec_available() {
	local out
	out="$(virsh_uri "$SOURCE_URI" qemu-agent-command "$SOURCE_DOMAIN" \
		'{"execute":"guest-info"}' 2>&1)" || {
		GUEST_EXEC_WHY="the guest agent did not respond on $SOURCE_DOMAIN (${out//$'\n'/ })"
		return 1
	}
	# Each supported command is its own JSON object, so splitting on '{' puts
	# one command's fields on one line regardless of key order.
	if printf '%s' "$out" | tr '{' '\n' | grep '"name"[[:space:]]*:[[:space:]]*"guest-exec"' | grep_q '"enabled"[[:space:]]*:[[:space:]]*true'; then
		return 0
	fi
	GUEST_EXEC_WHY="the guest agent is running but guest-exec is disabled -- on RHEL-family guests remove it from BLOCK_RPCS in /etc/sysconfig/qemu-ga and restart qemu-guest-agent"
	return 1
}

# guest_dirty -- rewrites GUEST_DIRTY_MIB MiB of random data inside the guest,
# synchronously, so the next sync has something real to copy.
#
# Always the SAME path. Rewriting one file in place keeps the guest's block
# allocation stable, so every round dirties a comparable number of blocks and
# the per-round transferred_bytes in results.csv is a flat line any deviation
# stands out against. A fresh file per round would instead grow the image
# monotonically across twenty rounds and drift the runtime with it.
#
# conv=fsync is not optional: libvirt's dirty bitmap tracks writes that reach
# the virtual block device. A dd that returns with its data still in the
# guest's page cache leaves the bitmap empty and the next incremental sync
# copies nothing -- the exact failure this whole mechanism exists to avoid.
guest_dirty() {
	local out pid status waited=0
	out="$(virsh_uri "$SOURCE_URI" qemu-agent-command "$SOURCE_DOMAIN" \
		"{\"execute\":\"guest-exec\",\"arguments\":{\"path\":\"/bin/dd\",\"arg\":[\"if=/dev/urandom\",\"of=${GUEST_DIRTY_PATH}\",\"bs=1M\",\"count=${GUEST_DIRTY_MIB}\",\"conv=fsync\"],\"capture-output\":true}}" 2>&1)" \
		|| { warn "guest-exec dd failed on $SOURCE_DOMAIN: ${out//$'\n'/ }"; return 1; }

	pid="$(printf '%s' "$out" | grep -o '"pid"[[:space:]]*:[[:space:]]*[0-9]*' | grep -o '[0-9]*$' | head -1)"
	[ -n "$pid" ] || { warn "guest-exec returned no pid: ${out//$'\n'/ }"; return 1; }

	# guest-exec is asynchronous -- it returns a pid immediately. Without this
	# poll the next sync's checkpoint would be taken while dd is still running,
	# and each round would copy an arbitrary fraction of the write.
	while [ "$waited" -lt "${GUEST_DIRTY_TIMEOUT:-120}" ]; do
		status="$(virsh_uri "$SOURCE_URI" qemu-agent-command "$SOURCE_DOMAIN" \
			"{\"execute\":\"guest-exec-status\",\"arguments\":{\"pid\":${pid}}}" 2>&1)" || true
		if printf '%s' "$status" | grep_q '"exited"[[:space:]]*:[[:space:]]*true'; then
			if printf '%s' "$status" | grep_q '"exitcode"[[:space:]]*:[[:space:]]*0'; then
				return 0
			fi
			warn "dd inside $SOURCE_DOMAIN exited non-zero: ${status//$'\n'/ }"
			return 1
		fi
		sleep 2
		waited=$((waited + 2))
	done
	warn "dd inside $SOURCE_DOMAIN did not finish within ${GUEST_DIRTY_TIMEOUT:-120}s"
	return 1
}

# --- Stage 3: -reinit-after-failures -----------------------------------------

# Must match libvirtsync's own metadataNamespace constant (pkg/libvirtsync/
# libvirt.go) -- this is vmsync's metadata block's own namespace URI, not a
# libvirt connection URI. Everything here keys on the URI rather than on a
# prefix, and so does the xpath in vmsync_meta_field (local-name()), because
# the prefix a domain's block carries depends on which vmsync version last
# wrote it and on what libvirt did to it afterwards.
VMSYNC_METADATA_URI="http://vmsync.org/xmlns/libvirt/domain/1.0"

# Must match libvirtsync.TestFaultFailureDefine (pkg/libvirtsync/libvirt.go).
# vmsync rejects an unknown -test value at startup, so a rename there shows up
# here as an immediate, explicit "unknown -test fault" rather than as a stage
# that quietly stops testing anything.
VMSYNC_TEST_FAILURE_DEFINE="failure-define"

# Must match libvirtsync.TestFaultDieWritingBase, and the same reasoning
# applies: a rename there becomes an immediate "unknown -test fault" here
# rather than a stage that silently stops reaching the state it is about.
# Stage 16 additionally refuses to draw any conclusion from a non-zero exit it
# cannot tie to the injection line, precisely because that is what a removed
# fault looks like.
VMSYNC_TEST_DIE_WRITING_BASE="die-writing-base"

# The one injectable fault that is not a failure: the run takes the
# target-side run lock and then goes silent for ever, which is what a
# partitioned or powered-off driver looks like from the target. Stage 21 needs
# that state and cannot produce it from an ordinary sync -- see the comment at
# its own use, and libvirtsync.TestFaultStallAfterLock for why killing a run
# instead proves nothing.
VMSYNC_TEST_STALL_AFTER_LOCK="stall-after-lock"

# reinit_missing_target: stage 3's second question. The failure count lives in
# the target VM's metadata, so with no target VM nothing is ever counted, and a
# first sync that fails once is refused for good. -reinit-after-failures has to
# rebuild there instead of waiting for a count that cannot climb.
#
# The state is made by undefining the target VM under a replica that works:
# what is left is its disks and the source's checkpoint, which is what a first
# sync leaves when it dies after copying.
reinit_missing_target() {
	local sc=reinit-after-failures n="${REINIT_AFTER_FAILURES_N:-3}" ok
	local refused_label="without the option a sync with no target VM is refused"
	local rebuilt_label="-reinit-after-failures rebuilds when the target VM is missing"
	local defined_label="and the target VM is defined again"

	if [ "$DRY_RUN" = yes ]; then
		fo_check "$sc" "$refused_label" 0
		fo_check "$sc" "$rebuilt_label" 0
		fo_check "$sc" "$defined_label" 0
		return 0
	fi
	if ! virsh_uri "$TARGET_URI" undefine "$TARGET_DOMAIN" --keep-nvram >/dev/null 2>&1; then
		ungraded_row "$sc" "$refused_label" SKIP "the target VM could not be undefined, so the state under test was never reached"
		ungraded_row "$sc" "$rebuilt_label" SKIP "the target VM could not be undefined"
		ungraded_row "$sc" "$defined_label" SKIP "the target VM could not be undefined"
		return 0
	fi

	# The control: without it, a PASS below could be a sync that never refuses.
	bench_sync "$sc" no-target-plain
	if [ "$RUN_RC" != 0 ]; then ok=0; else ok=1; fi
	fo_check "$sc" "$refused_label" "$ok" \
		"exit 0 with no target VM and no -reinit-after-failures, so this state is not the stuck one and the check below proves nothing"

	bench_sync "$sc" no-target-forced "-reinit-after-failures=$n"
	ok=1
	if [ "$RUN_RC" = 0 ] && grep_q 'forcing a reinit' "$RUN_LOG"; then ok=0; fi
	fo_check "$sc" "$rebuilt_label" "$ok" \
		"exit $RUN_RC. With no target VM there is nowhere to count failures, so a first sync that failed once is refused on every later run. $(log_reason "$RUN_LOG")"

	if virsh_uri "$TARGET_URI" dominfo "$TARGET_DOMAIN" >/dev/null 2>&1; then ok=0; else ok=1; fi
	fo_check "$sc" "$defined_label" "$ok" \
		"$TARGET_DOMAIN is still undefined on the target. Bring the pair back with a -reinit"
	return 0
}

stage_reinit_after_failures() {
        log "=== Stage 3: -reinit-after-failures ==="
        local n="${REINIT_AFTER_FAILURES_N:-3}"

        # Own baseline first, same as Stage 2/4 -- RecordTargetSyncFailure is a
        # documented no-op against a target domain that doesn't exist yet ("has
        # nothing to record against"), so without this, running Stage 3 before
        # Stage 1 ever created the target (e.g. --stages reinit in isolation)
        # induces N failures that never actually persist: failure_count stays 0
        # forever and -reinit-after-failures never trips. This doesn't rely on
        # Stage 1 having run at all, so Stage 3 is self-sufficient like the
        # other stages.
        bench_sync reinit-after-failures baseline -reinit
        if [ "$RUN_RC" != 0 ] && [ "$DRY_RUN" != yes ]; then
                warn "baseline full sync for reinit-after-failures testing failed (see $RUN_LOG) -- aborting stage 3$(bench_sync_hint)"
                return 1
        fi

        # Induce N genuine, repeatable incremental-sync failures by removing
        # the target's own vmsync metadata (last_checkpoint included) -- this
        # is the real-world scenario -reinit-after-failures exists to auto-heal
        # (see main.go's own unverifiableCheckpointMetadataError: "if this
        # target was manually redefined, restored from an old XML, or is
        # otherwise missing vmsync's own metadata, its on-disk state cannot be
        # trusted as a base for an incremental copy"), not an artificial
        # "source domain doesn't exist" failure that says nothing about
        # whether the incremental sync mechanism itself is broken. The source
        # domain stays real and untouched throughout -- only the target's own
        # bookkeeping is removed. A failed run never calls UpdateSyncMetadata,
        # so this corruption persists across every induced attempt below,
        # until the final -reinit trigger run overwrites it with a fresh,
        # consistent value.
        if [ "$DRY_RUN" != yes ]; then
                log "removing target vmsync metadata to induce $n genuine checkpoint-chain-inconsistency failures"
                virsh_uri "$TARGET_URI" metadata "$TARGET_DOMAIN" --uri "$VMSYNC_METADATA_URI" --remove --config \
                        || { warn "could not remove target vmsync metadata for reinit-after-failures testing -- aborting stage 3"; return 1; }
        fi

        log "inducing $n consecutive failures against the real target"
        local i
        for i in $(seq 1 "$n"); do
                bench_sync reinit-after-failures "induce-$i" "-reinit-after-failures=$n"
                if [ "$RUN_RC" = 0 ] && [ "$DRY_RUN" != yes ]; then
                        warn "induced-failure run #$i unexpectedly succeeded (exit=0) -- check $RUN_LOG, this test's assumptions may not hold in your environment"
                fi
        done

        log "running a real, correct sync with -reinit-after-failures=$n -- expecting it to force a full resync instead of the incremental one it would otherwise do"
        bench_sync reinit-after-failures trigger "-reinit-after-failures=$n"

        if [ "$DRY_RUN" = yes ]; then
                :
        elif [ "$RUN_RC" = 0 ] && grep -q 'starting full pull backup' "$RUN_LOG" 2>/dev/null; then
                log "   PASS: -reinit-after-failures=$n correctly forced a full resync after $n induced failures"
                results_row "$CSV" reinit-after-failures result 0 "" "" "" "" "" "PASS forced full resync"
        else
                warn "FAIL: expected a forced full resync after $n induced failures, see $RUN_LOG"
                results_row "$CSV" reinit-after-failures result 1 "" "" "" "" "" "FAIL no forced resync observed"
        fi

        # The false-positive guard for the interrupted-rebuild refusal, made
        # here because this stage ends with the exact run that arms it: a
        # forced full resync renames the replica aside and writes new bases,
        # so it writes replica_incomplete before it starts and must clear it in
        # the write that records success.
        #
        # Stage 16 proves the field is written and refused on. This proves it
        # does not SURVIVE a run that worked -- and the cost of getting that
        # wrong is worse than the refusal never existing: every replica in the
        # estate would be force-only after its first full sync, and operators
        # would learn to type -force-promote without reading what it said.
        if [ "$DRY_RUN" != yes ] && [ "$RUN_RC" = 0 ]; then
                local marker
                marker="$(replica_incomplete "$TARGET_URI" "$TARGET_DOMAIN")"
                if [ -z "$marker" ]; then
                        log "   PASS: the forced full resync left no replica_incomplete behind"
                        results_row "$CSV" reinit-after-failures no-incomplete-marker 0 "" "" "" "" "" "PASS successful reinit cleared the marker"
                else
                        warn "FAIL: the target still carries replica_incomplete='$marker' after a forced full resync that reported success -- every -promote of this replica is now refused until another sync clears it"
                        results_row "$CSV" reinit-after-failures no-incomplete-marker 1 "" "" "" "" "" "FAIL successful reinit left the marker armed"
                fi
        fi

        reinit_missing_target
        return 0
}

# --- Stage 4: external snapshot lifecycle -----------------------------------

# stage_external_snapshot exercises the exact scenario libvirt's own
# checkpoint API restricts: "the creation of checkpoints when external
# snapshots exist is currently forbidden". vmsync tolerates this (see
# libvirtsync.IsCheckpointBlockedBySnapshot) by syncing incrementally
# against the existing checkpoint without advancing the chain, rather than
# failing the run outright -- this stage proves that tolerance path is
# real and the data it produces is still correct, not just that the flag
# exists. It also checks the one thing that made this fragile enough to be
# worth a dedicated regression test in the first place: target-side
# naming (disk.QcowDisk.RootSource) must stay pinned to the disk's stable,
# pre-snapshot name throughout, or the target's on-disk path would silently
# drift out from under it the moment a snapshot exists.
#
# Requires the SOURCE domain to be running (see require_dom_running's own
# comment) -- unlike the target, this harness never controls the source's
# power state, so it skips outright rather than trying to start it.

# Every overlay this stage creates is named with this prefix, and the
# precondition below recognises leftovers by it. One constant rather than the
# literal in two places: the two must agree, or the check silently stops
# seeing exactly the files it exists to find.
EXTSNAP_PREFIX="vmsync-bench-extsnap-"

# ext_snapshot_precondition -- refuse to start stage 4 against a source disk
# that is not already flat. 0 to proceed, 1 to abort the stage.
#
# This is the only stage that touches the SOURCE domain's disks, and what it
# is safe to conclude depends on what it finds already there. Three conditions
# make it wrong to begin:
#
#   * A pre-existing backing chain. This is no longer a question of blast
#     radius -- cleanup is snapshot-delete, which unwinds the snapshot this
#     stage created and leaves anybody else's structure alone. It is a
#     question of what the stage would be measuring. The "after the snapshot
#     is gone" phase asserts the checkpoint chain resumes advancing, and
#     against a source that still carries somebody else's snapshot afterwards
#     that assertion is simply false -- it would fail, and blame vmsync for
#     a snapshot this harness never created.
#
#   * The source already running on a bench overlay: a previous stage 4 died
#     between snapshot-create-as and the delete. Continuing would stack a
#     second overlay on the first, and the leftover would then be load-bearing
#     underneath it.
#
#   * A bench overlay on any OTHER disk. Naming one disk in --diskspec does
#     not stop libvirt snapshotting the rest, and for a long time this stage
#     both snapshotted the whole domain and cleaned up exactly one disk of it,
#     so the other disks stacked one overlay per run with nothing looking at
#     them. The create side now excludes them and the delete side would unwind
#     them anyway; this check is what makes the failure visible if either ever
#     stops being true, and what catches the chains left over from before.
#
# Leftover overlay FILES are a different matter and only get reported: once
# the checks above have established the live disk is flat, nothing in the
# source domain's chain can reference them. They are still worth naming --
# the overlay filename is derived from the bench PID, so a recycled PID makes
# snapshot-create-as collide with one -- but they are not a reason to refuse
# to run, and this harness deletes only overlays it created itself rather
# than guessing at ownership of files on a shared host.
ext_snapshot_precondition() {
        local active dir depth stale overlays

        active="$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$TAMPER_DISK_DEV")" || true
        if [ -z "$active" ]; then
                warn "FAIL: could not resolve the source path of $SOURCE_DOMAIN's $TAMPER_DISK_DEV disk -- aborting stage 4 rather than snapshotting a chain this harness cannot see"
                results_row "$CSV" ext-snapshot precondition 1 "" "" "" "" "" "FAIL source disk path unresolvable"
                return 1
        fi

        case "$active" in
        *"$EXTSNAP_PREFIX"*)
                warn "FAIL: $SOURCE_DOMAIN's $TAMPER_DISK_DEV is currently running on a leftover bench overlay ($active) -- an earlier stage 4 died between snapshot-create-as and snapshot-delete. Aborting. To repair: if 'virsh -c $SOURCE_URI snapshot-list --domain $SOURCE_DOMAIN' still lists the snapshot, 'virsh -c $SOURCE_URI snapshot-delete --domain $SOURCE_DOMAIN --snapshotname NAME' undoes it completely; if its metadata is already gone, libvirt no longer knows about it and only 'virsh -c $SOURCE_URI blockcommit $SOURCE_DOMAIN $TAMPER_DISK_DEV --active --pivot --wait' can merge it back. Then re-run"
                results_row "$CSV" ext-snapshot precondition 1 "" "" "" "" "" "FAIL source running on leftover bench overlay"
                return 1
                ;;
        esac

        # The same question asked of every OTHER disk, which is where this went
        # wrong before: a lone --diskspec does not stop libvirt snapshotting the
        # rest of the domain (see stage_external_snapshot), so the collateral
        # overlays stacked up on disks nothing here was looking at. The create
        # side is fixed; this is the check that would have caught it, and the
        # one that catches the leftovers from before the fix.
        local otherdev otheractive stacked=""
        while read -r otherdev; do
                [ -n "$otherdev" ] || continue
                [ "$otherdev" = "$TAMPER_DISK_DEV" ] && continue
                otheractive="$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$otherdev")" || true
                case "$otheractive" in
                *"$EXTSNAP_PREFIX"*)
                        stacked="${stacked}${stacked:+ }${otherdev}=${otheractive}(depth $(disk_backing_depth "$SOURCE_URI" "$SOURCE_DOMAIN" "$otherdev"))"
                        ;;
                esac
        done < <(domain_disk_devs "$SOURCE_URI" "$SOURCE_DOMAIN")

        if [ -n "$stacked" ]; then
                warn "FAIL: $SOURCE_DOMAIN is running on leftover bench overlays on disks this stage never meant to snapshot: $stacked. Earlier bench runs snapshotted the whole domain but cleaned up only $TAMPER_DISK_DEV, so these stacked up one per run. Aborting stage 4 rather than adding another. snapshot-delete cannot undo these: the old cleanup dropped each snapshot's metadata with --metadata, so libvirt no longer knows they exist and only a manual merge is left. For each disk above: read the chain ('virsh -c $SOURCE_URI dumpxml $SOURCE_DOMAIN') and confirm every entry above the real base carries '${EXTSNAP_PREFIX}' -- a foreign snapshot in there must not be flattened -- then 'virsh -c $SOURCE_URI blockcommit $SOURCE_DOMAIN DEV --active --pivot --wait --base /path/to/the/real/base.qcow2', which merges the whole bench stack into the base in one job, and delete the freed overlay files afterwards"
                results_row "$CSV" ext-snapshot precondition 1 "" "" "" "" "" "FAIL leftover bench overlays on non-tamper disks"
                return 1
        fi

        depth="$(disk_backing_depth "$SOURCE_URI" "$SOURCE_DOMAIN" "$TAMPER_DISK_DEV")"
        if [ "$depth" -gt 0 ]; then
                warn "FAIL: $SOURCE_DOMAIN's $TAMPER_DISK_DEV already sits on a ${depth}-level backing chain below $active -- aborting stage 4. The cleanup (snapshot-delete) would leave that chain alone, so this is not about damaging it: it is that the stage's closing assertion, 'the checkpoint chain resumes advancing once the snapshot is gone', cannot hold on a source that still carries somebody else's snapshot afterwards. Running anyway would fail the stage and blame vmsync for a snapshot this harness never created"
                results_row "$CSV" ext-snapshot precondition 1 "" "" "" "" "" "FAIL pre-existing backing chain (depth=$depth)"
                return 1
        fi

        stale="$(virsh_uri "$SOURCE_URI" snapshot-list --domain "$SOURCE_DOMAIN" --name 2>/dev/null | grep "^${EXTSNAP_PREFIX}" || true)"
        if [ -n "$stale" ]; then
                warn "FAIL: $SOURCE_DOMAIN still carries snapshot metadata from an earlier stage 4 ($(printf '%s' "$stale" | tr '\n' ' ')) -- the disk itself is flat, so this is stale bookkeeping only, but leaving it would let snapshot-create-as collide on the name. Clear it with 'virsh -c $SOURCE_URI snapshot-delete --domain $SOURCE_DOMAIN --snapshotname NAME --metadata' and re-run"
                results_row "$CSV" ext-snapshot precondition 1 "" "" "" "" "" "FAIL stale bench snapshot metadata"
                return 1
        fi

        dir="$(dirname "$active")"
        overlays="$(run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "ls -1 '${dir}'/*${EXTSNAP_PREFIX}* 2>/dev/null" || true)"
        if [ -n "$overlays" ]; then
                warn "$SOURCE_DOMAIN's disk directory still holds overlay files from interrupted stage 4 runs. Not a failure -- the live disk is flat, so nothing references them -- but the overlay name is derived from the bench PID, and a recycled PID would make snapshot-create-as collide with one of these: $(printf '%s' "$overlays" | tr '\n' ' ')"
        fi

        log "   precondition OK: $SOURCE_DOMAIN's $TAMPER_DISK_DEV is a flat image ($active) with no bench snapshot metadata left over"
        results_row "$CSV" ext-snapshot precondition 0 "" "" "" "" "" "PASS source disk flat, no stale bench snapshot metadata"
        return 0
}

# ext_snapshot_take NAME [ARGS] -- an external, disk-only snapshot of
# TAMPER_DISK_DEV, and of that disk alone. ARGS go to snapshot-create-as:
# --no-metadata makes the overlay and leaves no record of it in libvirt.
#
# Naming ONE disk in --diskspec does not limit the snapshot to it. libvirt
# snapshots every disk it is not told to skip, and gives the unnamed ones an
# auto-derived overlay name (<base>.<snapshot name>) -- so a lone
# "--diskspec vda,snapshot=external" on a two-disk domain silently redirects
# vdb onto an overlay too. snapshot=no is the only way to say it; there is no
# "these disks only" form.
#
# The stage is scoped to one disk and takes one disk: TAMPER_DISK_DEV is the
# only disk the precondition established is safe to redirect, and the only one
# the assertions look at. Snapshotting the rest would be an unasked-for
# redirect of a production source's disks to prove nothing extra.
ext_snapshot_take() {
	local name="$1"
	shift
	local -a snapspec=(--diskspec "${TAMPER_DISK_DEV},snapshot=external")
	local other alldevs
	alldevs="$(domain_disk_devs "$SOURCE_URI" "$SOURCE_DOMAIN")"
	# An empty enumeration is not "a single-disk domain", it is "domblklist
	# did not answer" -- and the two differ by the whole domain getting
	# snapshotted. Refuse rather than fall back to that.
	if [ -z "$alldevs" ]; then
		warn "could not enumerate $SOURCE_DOMAIN's disks, so the other disks cannot be excluded from the snapshot -- aborting stage 4 rather than redirecting disks this stage never meant to touch"
		results_row "$CSV" ext-snapshot precondition 1 "" "" "" "" "" "FAIL disk enumeration failed, snapshot not attempted"
		return 1
	fi
	while read -r other; do
		[ -n "$other" ] || continue
		[ "$other" = "$TAMPER_DISK_DEV" ] && continue
		snapspec+=(--diskspec "${other},snapshot=no")
	done <<<"$alldevs"

	log "creating an external, disk-only snapshot '$name' on source disk $TAMPER_DISK_DEV (${#snapspec[@]} diskspec(s): every other disk excluded with snapshot=no${*:+; $*})"
	virsh_uri "$SOURCE_URI" snapshot-create-as --domain "$SOURCE_DOMAIN" --name "$name" \
		"${snapspec[@]}" --disk-only --atomic "$@" ||
		{
			warn "failed to create external snapshot '$name' on $SOURCE_DOMAIN -- aborting stage 4 (--atomic means either it's fully created or fully rolled back; nothing should be left half-done)"
			return 1
		}
}

# ext_snapshot_merge OVERLAY -- merge TAMPER_DISK_DEV's overlay back into the
# file underneath with blockcommit, then delete the overlay file. For a
# snapshot libvirt has no record of, or whose record is to be left behind:
# snapshot-delete can do neither.
#
# A failure is a die(), like the stage's own snapshot-delete: a half-merged
# chain on the SOURCE is not something to carry into the stages after this.
ext_snapshot_merge() {
	local overlay="$1" active
	virsh_uri "$SOURCE_URI" blockcommit "$SOURCE_DOMAIN" "$TAMPER_DISK_DEV" --active --pivot --wait >/dev/null ||
		die "blockcommit failed for $SOURCE_DOMAIN/$TAMPER_DISK_DEV -- STOP: the source domain's disk chain may now be in an inconsistent state, inspect it by hand ('virsh -c $SOURCE_URI dumpxml $SOURCE_DOMAIN' for the chain, 'virsh -c $SOURCE_URI blockjob $SOURCE_DOMAIN $TAMPER_DISK_DEV' for a merge still running) before continuing"
	active="$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$TAMPER_DISK_DEV")" || true
	case "$active" in
	"" | *"$EXTSNAP_PREFIX"*)
		die "blockcommit reported success but $SOURCE_DOMAIN's $TAMPER_DISK_DEV is on '${active:-<unreadable>}' -- STOP: the source has not been returned to a flat chain, inspect it by hand before re-running"
		;;
	esac
	# Only a file this stage named, and only once nothing runs on it.
	case "$overlay" in
	*"$EXTSNAP_PREFIX"*) run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "rm -f '$overlay'" </dev/null >/dev/null 2>&1 || warn "could not delete the merged overlay $overlay on $SOURCE_HOST; nothing references it, and the precondition will report it on the next run" ;;
	esac
}

# --- 4f, 4g: what -ignore-external-snapshot sees ------------------------------
#
# The flag skips a run while the source sits on an external snapshot, so that
# another tool's snapshot is neither copied on top of nor held up by a copy.
# vmsync decides that from the DISK: the file a disk was on when the last sync
# made its checkpoint is now a backing file of the file it is on. It used to
# count libvirt's snapshot records, and a snapshot can exist without a record
# and a record can outlive its snapshot. The two phases are those two cases.
#
# Both leave the source as they found it: flat, with no record.
ext_snapshot_flag_phase() {
	local sc=ext-snapshot ok name overlay before after count

	# --- 4f: a snapshot libvirt keeps no record of ---------------------------
	#
	# --no-metadata, which is how backup scripts take theirs: the overlay is
	# real and `virsh snapshot-list` is empty.
	log "--- 4f: a snapshot taken with --no-metadata is still a snapshot ---"
	name="${EXTSNAP_PREFIX}$$-nometa"
	ext_snapshot_take "$name" --no-metadata || return 1
	overlay="$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$TAMPER_DISK_DEV")" || true

	# The fixture, checked: on an overlay, and unknown to libvirt. Without
	# both, the run below would be testing what the phases above already do.
	ok=1
	case "$overlay" in
	*"$EXTSNAP_PREFIX"*) virsh_uri "$SOURCE_URI" snapshot-list --domain "$SOURCE_DOMAIN" --name 2>/dev/null | grep_q -x "$name" || ok=0 ;;
	esac
	fo_check "$sc" "the source runs on an overlay libvirt has no record of" "$ok" \
		"$TAMPER_DISK_DEV is on '${overlay:-<unreadable>}' and 'virsh snapshot-list' $(virsh_uri "$SOURCE_URI" snapshot-list --domain "$SOURCE_DOMAIN" --name 2>/dev/null | grep_q -x "$name" && echo "lists" || echo "does not list") '$name'"

	before="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
	bench_sync "$sc" unrecorded-flag -ignore-external-snapshot
	after="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
	ok=1
	if [ "$RUN_RC" = 0 ] && grep_q 'ignore-external-snapshot is set, skipping sync' "$RUN_LOG" && [ -n "$before" ] && [ "$after" = "$before" ]; then ok=0; fi
	fo_check "$sc" "-ignore-external-snapshot skips a run on a snapshot that has no record" "$ok" \
		"exit=$RUN_RC, the replica's last_checkpoint was '$before' and is '$after'. $TAMPER_DISK_DEV runs on $overlay and libvirt lists no snapshot: a vmsync that counts libvirt's records sees none and syncs on top of it. $(log_reason "$RUN_LOG")"

	# Without the flag the same snapshot is copied on top of, and that has to
	# be visible: it is the sync that makes a later rollback cost a -reinit.
	bench_sync "$sc" unrecorded-sync -verify=fast
	count="$(prom_sum "$RUN_PROM" vmsync_external_snapshot_count)"
	ok=1
	if [ "$RUN_RC" = 0 ] && [ "$count" -ge 1 ]; then ok=0; fi
	fo_check "$sc" "without the flag the sync runs on top of it and the metric counts the disk" "$ok" \
		"exit=$RUN_RC, vmsync_external_snapshot_count=$count with $TAMPER_DISK_DEV on $overlay. $(log_reason "$RUN_LOG")"
	if grep_q 'WARNING.*runs on top of an external snapshot' "$RUN_LOG"; then ok=0; else ok=1; fi
	fo_check "$sc" "and it warns that the snapshot is being copied on top of" "$ok" \
		"no WARNING about running on top of an external snapshot in $RUN_LOG, so nothing tells an operator that rolling this snapshot back will cost a -reinit"

	ext_snapshot_merge "$overlay"
	bench_sync "$sc" unrecorded-merged -verify=fast
	ok=1
	if [ "$RUN_RC" = 0 ] && grep_q 'starting incremental pull backup' "$RUN_LOG"; then ok=0; fi
	fo_check "$sc" "once it is merged back the chain goes on incrementally" "$ok" \
		"exit=$RUN_RC after blockcommit merged the overlay back; a sync that is not incremental means the bitmap did not come down with the merge. $(log_reason "$RUN_LOG")"

	# --- 4g: a record whose snapshot is gone -------------------------------
	#
	# A snapshot taken WITH a record and merged back with blockcommit, which
	# leaves the record behind. The disk is flat again; libvirt still lists a
	# snapshot.
	log "--- 4g: a record whose snapshot was merged back is not a snapshot ---"
	name="${EXTSNAP_PREFIX}$$-record"
	ext_snapshot_take "$name" || return 1
	overlay="$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$TAMPER_DISK_DEV")" || true
	ext_snapshot_merge "$overlay"

	if virsh_uri "$SOURCE_URI" snapshot-list --domain "$SOURCE_DOMAIN" --name 2>/dev/null | grep_q -x "$name"; then ok=0; else ok=1; fi
	fo_check "$sc" "the source is flat again and libvirt still lists the merged snapshot" "$ok" \
		"'virsh snapshot-list' no longer lists '$name' after the merge, so there is no leftover record for the run below to be misled by"

	before="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
	bench_sync "$sc" leftover-record-flag -ignore-external-snapshot -verify=fast
	after="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
	ok=1
	if [ "$RUN_RC" = 0 ] && grep_q 'starting incremental pull backup' "$RUN_LOG" && [ -n "$after" ] && [ "$after" != "$before" ]; then ok=0; fi
	fo_check "$sc" "-ignore-external-snapshot does not skip for a record with no snapshot behind it" "$ok" \
		"exit=$RUN_RC, the replica's last_checkpoint was '$before' and is '$after'. The disk is flat and only the record of '$name' is left: a vmsync that counts records skips this domain on every run, with exit 0, for as long as the record stays. $(log_reason "$RUN_LOG")"

	# The record is this stage's own.
	virsh_uri "$SOURCE_URI" snapshot-delete --domain "$SOURCE_DOMAIN" --snapshotname "$name" --metadata >/dev/null 2>&1 ||
		warn "could not drop the record of snapshot '$name' on $SOURCE_DOMAIN. The disk is flat, so this is bookkeeping only; clear it with 'virsh -c $SOURCE_URI snapshot-delete --domain $SOURCE_DOMAIN --snapshotname $name --metadata', or the precondition refuses the next run"
	return 0
}

stage_external_snapshot() {
        log "=== Stage 4: external snapshot lifecycle (sync while a snapshot exists, then after it's removed) ==="

        if [ "$DRY_RUN" != yes ]; then
                stage_needs_target_shutoff "$CSV" ext-snapshot "stage snapshot" || return 0
                require_dom_running "$SOURCE_URI" "$SOURCE_DOMAIN" "source"
                ext_snapshot_precondition || return 1
        fi

        # A real baseline first (not just "some prior sync, whenever") so the
        # "while a snapshot exists" sync below is guaranteed to be a genuine
        # INCREMENTAL run. That distinction matters: the checkpoint failing
        # is only ever tolerated for an incremental sync (parent != "") -- a
        # full sync (parent == "") has no earlier checkpoint to fall back on,
        # so the exact same failure is fatal there by design (see main.go's own
        # comment next to that check). Without this baseline, a first-ever sync
        # of this domain would hit that fatal path instead of the tolerant one
        # this stage exists to test.
        bench_sync ext-snapshot baseline -reinit
        if [ "$RUN_RC" != 0 ] && [ "$DRY_RUN" != yes ]; then
                warn "baseline full sync for external-snapshot testing failed (see $RUN_LOG) -- aborting stage 4$(bench_sync_hint)"
                return 1
        fi

        local target_path_before=""
        if [ "$DRY_RUN" != yes ]; then
                target_path_before="$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$TAMPER_DISK_DEV")" || true
        fi

        local snap_name="${EXTSNAP_PREFIX}$$"
        local overlay_path=""
        if [ "$DRY_RUN" != yes ]; then
                ext_snapshot_take "$snap_name" || return 1
                # "|| true": same reasoning as the tamper test's own lookup -- fall
                # through to a specific, actionable message rather than dying here
                # with none.
                overlay_path="$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$TAMPER_DISK_DEV")" || true
                log "source disk now redirected to overlay: ${overlay_path:-<could not resolve>}"
        fi

        log "--- syncing while the external snapshot exists (expect: sync+verify succeed and the target path stays stable) ---"
        bench_sync ext-snapshot during-snapshot -verify=fast
        if [ "$DRY_RUN" != yes ]; then
                local snap_count=0
                local target_path_during=""
                if [ "$RUN_RC" = 0 ]; then
                        snap_count="$(prom_sum "$RUN_PROM" vmsync_external_snapshot_count)"
                        target_path_during="$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$TAMPER_DISK_DEV")" || true
                fi

                if [ "$RUN_RC" != 0 ]; then
                        warn "FAIL: sync+verify while an external snapshot existed did not succeed (exit=$RUN_RC) -- see $RUN_LOG"
                        results_row "$CSV" ext-snapshot during-snapshot-result 1 "" "" "" "" "" "FAIL sync did not succeed with snapshot present"
                elif [ "$snap_count" -lt 1 ]; then
                        # vmsync counts the source domain's external snapshots
                        # itself and reports them as
                        # vmsync_external_snapshot_count. Zero here means the
                        # snapshot this stage just created was not visible to
                        # the sync at all, so nothing below would be testing
                        # what it claims to -- this is the real "did the
                        # snapshot take effect?" check, which the old version
                        # only ever asked rhetorically in a warning message.
                        warn "FAIL: vmsync reported vmsync_external_snapshot_count=$snap_count during the sync, but this stage created an external snapshot on $TAMPER_DISK_DEV -- the snapshot did not take effect, or the metric is broken; see $RUN_LOG"
                        results_row "$CSV" ext-snapshot during-snapshot-result 1 "" "" "" "" "" "FAIL snapshot not visible to vmsync (count=$snap_count)"
                elif [ -n "$target_path_before" ] && [ "$target_path_during" != "$target_path_before" ]; then
                        warn "FAIL: target disk path changed while the snapshot existed (before='$target_path_before' during='$target_path_during') -- RootSource-based naming should have kept this stable"
                        results_row "$CSV" ext-snapshot during-snapshot-result 1 "" "" "" "" "" "FAIL target path drifted during snapshot"
                elif grep -q 'checkpoint creation blocked by an existing external snapshot' "$RUN_LOG" 2>/dev/null; then
                        log "   PASS: synced and verified with the external snapshot present; libvirt blocked the new checkpoint and vmsync's tolerance path handled it (vmsync_external_snapshot_count=$snap_count, target path unchanged)"
                        results_row "$CSV" ext-snapshot during-snapshot-result 0 "" "" "" "" "" "PASS synced+verified via tolerance path, count=$snap_count"
                else
                        # Not a failure. Whether libvirt refuses to create a
                        # checkpoint while an external snapshot exists is
                        # version-dependent, and newer libvirt/qemu pairs allow
                        # it. When they do, vmsync's tolerance path is simply
                        # never needed and the checkpoint chain keeps advancing
                        # normally. Treating "the fallback wasn't needed" as
                        # "the fallback is broken" would make a healthy run
                        # report a regression.
                        #
                        # The assertions that DO apply here -- the sync
                        # succeeded, the snapshot was genuinely visible to
                        # vmsync, and the target path did not drift -- are all
                        # checked above rather than behind the tolerance-log
                        # grep, which would skip them entirely whenever it
                        # didn't match.
                        log "   PASS: synced and verified with the external snapshot present; this libvirt permitted the checkpoint, so the tolerance path was not exercised (vmsync_external_snapshot_count=$snap_count, target path unchanged)"
                        results_row "$CSV" ext-snapshot during-snapshot-result 0 "" "" "" "" "" "PASS synced+verified, checkpoint not blocked by this libvirt, count=$snap_count"
                fi
        fi

        log "--- removing the external snapshot (snapshot-delete) ---"
        if [ "$DRY_RUN" != yes ]; then
                # snapshot-delete, not blockcommit: it is the inverse of the
                # operation that created this, and it is the one that knows
                # what "this" is. libvirt merges every disk the snapshot
                # covers, pivots each of them, removes the overlay files and
                # drops the metadata -- one call, whatever the snapshot turned
                # out to span. blockcommit knew about a single disk and a
                # single chain, which is precisely how the collateral overlays
                # got left behind: it committed the disk it was told about and
                # had nothing to say about the others.
                #
                # This is still the only place the harness can damage the
                # SOURCE domain, so a failure here is still a die(): a
                # half-merged chain on a production source is not something to
                # carry into another eight stages for the sake of finishing a
                # report.
                virsh_uri "$SOURCE_URI" snapshot-delete --domain "$SOURCE_DOMAIN" --snapshotname "$snap_name" \
                        || die "snapshot-delete failed for $SOURCE_DOMAIN/$snap_name -- STOP: the source domain's disk chain may now be in an inconsistent state, inspect it by hand ('virsh -c $SOURCE_URI dumpxml $SOURCE_DOMAIN' for the chains, 'virsh -c $SOURCE_URI blockjob $SOURCE_DOMAIN $TAMPER_DISK_DEV' for a merge still running) before continuing"

                # What the delete promised, checked rather than assumed. This
                # is the assertion whose absence let the leak run for as long
                # as it did: nothing ever looked at the domain again after
                # cleanup, so nothing noticed the chain had not gone back to
                # flat.
                local leftdev leftactive
                while read -r leftdev; do
                        [ -n "$leftdev" ] || continue
                        leftactive="$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$leftdev")" || true
                        case "$leftactive" in
                        *"$EXTSNAP_PREFIX"*)
                                warn "FAIL: snapshot-delete reported success but $SOURCE_DOMAIN's $leftdev is STILL running on a bench overlay ($leftactive) -- the source domain has not been returned to a flat chain and will accumulate another overlay on the next run. Inspect it by hand before re-running"
                                results_row "$CSV" ext-snapshot cleanup 1 "" "" "" "" "" "FAIL source still on a bench overlay after snapshot-delete"
                                ;;
                        esac
                done < <(domain_disk_devs "$SOURCE_URI" "$SOURCE_DOMAIN")

                if [ -n "$overlay_path" ] && run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "test -e '$overlay_path'" 2>/dev/null; then
                        warn "snapshot-delete left the overlay file $overlay_path behind on $SOURCE_HOST. The chain no longer references it, so this is disk space rather than a correctness problem -- but it is not what a successful delete should leave, and the precondition will report it on the next run"
                fi
        fi

        log "--- syncing again after the external snapshot is gone (expect: checkpoint chain resumes advancing) ---"
        bench_sync ext-snapshot after-snapshot -verify=fast
        if [ "$DRY_RUN" != yes ]; then
                if [ "$RUN_RC" != 0 ]; then
                        warn "FAIL: sync+verify after removing the external snapshot did not succeed (exit=$RUN_RC) -- see $RUN_LOG"
                        results_row "$CSV" ext-snapshot after-snapshot-result 1 "" "" "" "" "" "FAIL sync did not succeed after snapshot removal"
                elif grep -q 'checkpoint chain did not advance this run' "$RUN_LOG" 2>/dev/null; then
                        warn "FAIL: checkpoint chain still not advancing after the external snapshot was removed -- see $RUN_LOG"
                        results_row "$CSV" ext-snapshot after-snapshot-result 1 "" "" "" "" "" "FAIL checkpoint chain still not advancing"
                else
                        log "   PASS: synced and verified correctly after the external snapshot was removed, checkpoint chain resumed advancing"
                        results_row "$CSV" ext-snapshot after-snapshot-result 0 "" "" "" "" "" "PASS synced+verified after snapshot removed"
                fi
        fi

        # 4f and 4g, on the pair as the sub-tests above left it: synced, flat.
        if [ "$DRY_RUN" != yes ]; then
                ext_snapshot_flag_phase || return 1
        fi

        # 4e, last and on its own domain: the sub-tests above proved the
        # tolerated case (a snapshot present, chain intact, sync carries on).
        # This one checks that a chain COLLAPSE keeps every fragment of the
        # checkpoint's bitmap, which is the property those sub-tests rely on
        # without ever testing, and which nothing else here can reach.
        #
        # On by default. It was opt-in while it defined a domain on the
        # source hypervisor to ask a question nobody had answered; now that
        # the answer is known, it is a regression test for the mechanism
        # every incremental sync depends on, and one that only ever touches
        # its own throwaway domain. BENCH_BITMAP_CHAIN_PROBE=no still turns
        # it off for a host where defining a domain is unwelcome.
        if [ "${BENCH_BITMAP_CHAIN_PROBE:-yes}" = yes ]; then
                log "--- 4e: a flattened backing chain must keep the whole checkpoint bitmap ---"
                bitmap_chain_probe "$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$TAMPER_DISK_DEV")"
        else
                log "--- 4e: skipped (BENCH_BITMAP_CHAIN_PROBE=no; it defines a throwaway domain on $SOURCE_HOST) ---"
                results_row "$CSV" ext-snapshot bitmap-chain "" "" "" "" "" "" "SKIP opted out with BENCH_BITMAP_CHAIN_PROBE=no"
        fi
        return 0
}

# --- 4e: PROBE -- what libvirt does when a snapshot takes the bitmap away ----
#
# THE HAZARD, which is not the one vmsync's code was written to expect. A
# checkpoint's dirty bitmap lives inside whichever qcow2 was live when the
# checkpoint was taken. An external snapshot makes a NEW overlay live and
# pushes that file down into the backing chain, so the bitmap is still
# REACHABLE -- which is why the sub-tests above sync happily with a snapshot
# present, and why nothing here has ever failed. The bitmap only becomes
# unreachable when its layer leaves the chain altogether, and then the next
# incremental has no record of what changed.
#
# WHAT THIS ACTUALLY TESTS, after a first version got it backwards. libvirt
# does not refuse a checkpoint whose layer left the chain: it MERGES. On
# block-pull completion qemuBlockJobProcessEventCompletedPullBitmaps()
# unions every removed layer's fragment into the surviving image, before the
# chain is torn down. qemu contributes nothing -- block/stream.c has no
# bitmap code at all. So asserting that backup-begin must FAIL asserted the
# opposite of the documented behaviour, and the run that "passed" had in
# fact been handed a schema rejection.
#
# The merge is therefore the only thing standing between a flattened chain
# and an incremental that silently misses data, which is what this now
# checks: write before the snapshot, write after it, flatten, and require
# the surviving bitmap to still account for both.
#
# Measured end to end on libvirt 12.0.0 / qemu 10.2.2 before this was
# written: the merge happens, and a real pull backup's NBD export reports
# both the pre-snapshot and the post-snapshot extents.
#
# The loud variant, when there is no bitmap left to merge at all:
#
#   VIR_ERR_CHECKPOINT_INCONSISTENT, "missing or broken bitmap '%s' for
#   disk '%s'" -- src/qemu/qemu_backup.c, qemuBackupDiskPrepareOneBitmaps
#
# vmsync recognises nothing of the sort today, so the symptom is a sync that
# fails with a raw libvirt error and no statement that the remedy is -reinit.
#
# ON A THROWAWAY DOMAIN, not the bench source, and that is the whole design
# of this sub-test. The only reliable way to drop a layer out of a live
# chain is blockpull, which leaves the domain running on the overlay for
# good -- precisely the state the cleanup above calls damage and refuses to
# carry into later stages. So this builds its own domain, breaks that, and
# destroys it.
#
# A PROBE in stage 22's sense: it asks libvirt a question rather than
# grading vmsync. The assertion is numeric -- how many bytes the bitmap
# still calls dirty -- rather than textual, because libvirt's messages
# arrive in libvirtd's own locale and this harness cannot depend on their
# wording. Everything libvirt said is printed as evidence either way.
#
# It writes to the probe domain through `qemu-monitor-command --hmp qemu-io`,
# which taints the domain as far as libvirt is concerned. That is confined
# to the throwaway domain and never touches the bench source, and without it
# the bitmap stays empty and the sub-test cannot distinguish a working merge
# from a broken one.
BMPROBE_DOMAIN="vmsync-bench-bmprobe"
BMPROBE_PREFIX="vmsync-bench-bmprobe"
# Outside the bench's own 10809-10908/20809-21008 spans, so a probe backup
# server cannot collide with a sync that is running beside it. The control
# and the test each get their own, because the control's job is aborted
# rather than waited out and its port may not be free the instant after.
BMPROBE_PORT="${BMPROBE_PORT:-10999}"
BMPROBE_PORT2="$((BMPROBE_PORT + 1))"
# Set by bitmap_chain_probe before anything can need cleaning. A global on
# purpose: cleanup must not depend on a caller's local under `set -u`.
BMPROBE_DIR=""
# Resolved once the probe domain is running: the qdev path of its disk
# backend, and whichever JSON reader this host turned out to have.
BMPROBE_QDEV=""
BMPROBE_PY=""

# bmprobe_cleanup -- removes the throwaway domain and its files.
#
# Unconditional and idempotent: every exit from the probe runs it, including
# the ones that failed half way, because a leftover paused domain on a
# hypervisor is somebody's confusing morning.
bmprobe_cleanup() {
	[ "$DRY_RUN" = yes ] && return 0
	[ -n "$BMPROBE_DIR" ] || return 0
	virsh_uri "$SOURCE_URI" destroy "$BMPROBE_DOMAIN" >/dev/null 2>&1 || true
	virsh_uri "$SOURCE_URI" undefine "$BMPROBE_DOMAIN" --snapshots-metadata --checkpoints-metadata >/dev/null 2>&1 || true
	run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "rm -f '${BMPROBE_DIR}/${BMPROBE_PREFIX}'*" >/dev/null 2>&1 || true
}

# bmprobe_backup_xml PATH SCRATCH PORT -- an incremental pull backup request
# against cpt1, which is the call vmsync makes on every incremental sync.
#
# `incremental` is a child ELEMENT of <domainbackup>, not an attribute of it.
# Written as an attribute, libvirt rejects the request against
# domainbackup.rng before it ever looks at a bitmap -- see the control in
# step 3 for what that distinction cost this probe's first result.
bmprobe_backup_xml() {
	run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "cat > '$1' <<'BMPROBE_BK_EOF'
<domainbackup mode='pull'>
  <incremental>${BMPROBE_PREFIX}-cpt1</incremental>
  <server transport='tcp' name='127.0.0.1' port='$3'/>
  <disks>
    <disk name='vda' backup='yes' type='file'>
      <scratch file='$2'/>
    </disk>
  </disks>
</domainbackup>
BMPROBE_BK_EOF" >/dev/null 2>&1 || true
}

# A wrapper rather than a `trap ... RETURN`, which is what the first version
# used and which failed twice over: the trap body expanded a local of this
# function, so it died with `dir: unbound variable` under `set -u`, and a
# RETURN trap set inside a function is not scoped to that function, so it
# fired again when the STAGE returned. Cleanup here runs exactly once, after
# a body that is allowed to fail.
bitmap_chain_probe() {
	BMPROBE_DIR="$(dirname "$1")"

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" ext-snapshot bitmap-chain DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	# Anything left from an interrupted previous run, before anything else:
	# a stale definition makes `define` fail and the whole probe read as a
	# libvirt problem rather than as leftovers.
	bmprobe_cleanup
	bitmap_chain_probe_body || true
	bmprobe_cleanup
	return 0
}

# bmprobe_cpt1_bytes -- total bytes the checkpoint's bitmap calls dirty,
# summed over every layer of the chain that still has a copy of it.
#
# This, not the exit status of backup-begin, is the observable that decides
# whether a chain collapse lost anything: libvirt merges the removed layers'
# fragments into the survivor, and a merge that did not happen shows up here
# as a total that shrank.
bmprobe_cpt1_bytes() {
	local js
	js="$(virsh_uri "$SOURCE_URI" qemu-monitor-command "$BMPROBE_DOMAIN" \
		'{"execute":"query-named-block-nodes"}' 2>/dev/null)" || return 1
	[ -n "$js" ] || return 1
	if [ -n "$BMPROBE_PY" ]; then
		printf '%s' "$js" | "$BMPROBE_PY" -c 'import json,sys
d = json.load(sys.stdin).get("return") or []
print(sum(b["count"] for n in d for b in (n.get("dirty-bitmaps") or [])
          if b["name"] == sys.argv[1]))' "${BMPROBE_PREFIX}-cpt1" 2>/dev/null
	else
		printf '%s' "$js" | jq --arg n "${BMPROBE_PREFIX}-cpt1" \
			'[.return[]?."dirty-bitmaps"[]? | select(.name==$n) | .count] | add // 0' 2>/dev/null
	fi
}

# bmprobe_write OFFSET -- dirty 4 MiB through the guest's own block backend.
#
# The probe domain is paused and has no OS, so it can never write for itself,
# and a bitmap with nothing in it cannot demonstrate anything being lost --
# that is precisely why the first version of this sub-test could not tell a
# working merge from a broken one. HMP qemu-io addressed by qdev PATH reuses
# the device's existing BlockBackend; a plain node name makes qemu open a
# second writer and virtio-blk refuses to share it ("Permission conflict"),
# and qcow2 cannot be marked <shareable/> to work around that.
bmprobe_write() {
	virsh_uri "$SOURCE_URI" qemu-monitor-command "$BMPROBE_DOMAIN" --hmp \
		"qemu-io -d ${BMPROBE_QDEV} \"write $1 4M\"" >/dev/null 2>&1 || true
}

bitmap_chain_probe_body() {
	local sc=ext-snapshot ok dir disk xml out rc state i req live alias
	local before after

	dir="$BMPROBE_DIR"
	disk="${dir}/${BMPROBE_PREFIX}.qcow2"

	# Reading the bitmap needs a JSON parser. Without one the probe can
	# only observe exit statuses again, which is what made it useless.
	BMPROBE_PY=""
	for i in python3 python; do
		if command -v "$i" >/dev/null 2>&1; then BMPROBE_PY="$i"; break; fi
	done
	if [ -z "$BMPROBE_PY" ] && ! command -v jq >/dev/null 2>&1; then
		warn "SKIP 4e: neither python3 nor jq is available to read the bitmap, and this sub-test is only meaningful if it can"
		results_row "$CSV" "$sc" bitmap-chain "" "" "" "" "" "" "SKIP no JSON parser for the bitmap"
		return 0
	fi

	if ! run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "qemu-img create -f qcow2 '$disk' 64M" >/dev/null 2>&1; then
		warn "SKIP 4e: could not create the probe disk at $disk on $SOURCE_HOST"
		results_row "$CSV" "$sc" bitmap-chain "" "" "" "" "" "" "SKIP probe disk not creatable"
		return 0
	fi

	# type='kvm' to match what this host actually runs; the guest never
	# executes anything, so the accelerator is irrelevant to the result.
	# Started PAUSED on purpose: a checkpoint needs an ACTIVE domain, and a
	# domain with no bootable disk that is allowed to run will reset or exit
	# and take the probe with it.
	xml="${dir}/${BMPROBE_PREFIX}.xml"
	run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "cat > '$xml' <<'BMPROBE_XML_EOF'
<domain type='kvm'>
  <name>${BMPROBE_DOMAIN}</name>
  <memory unit='MiB'>128</memory>
  <vcpu>1</vcpu>
  <os><type arch='x86_64'>hvm</type></os>
  <devices>
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2'/>
      <source file='${disk}'/>
      <target dev='vda' bus='virtio'/>
    </disk>
  </devices>
</domain>
BMPROBE_XML_EOF" >/dev/null 2>&1 || true

	if ! out="$(virsh_uri "$SOURCE_URI" define "$xml" 2>&1)"; then
		warn "SKIP 4e: could not define the probe domain: $out"
		results_row "$CSV" "$sc" bitmap-chain "" "" "" "" "" "" "SKIP probe domain not definable"
		return 0
	fi
	if ! out="$(virsh_uri "$SOURCE_URI" start --paused "$BMPROBE_DOMAIN" 2>&1)"; then
		warn "SKIP 4e: could not start the probe domain paused: $out"
		results_row "$CSV" "$sc" bitmap-chain "" "" "" "" "" "" "SKIP probe domain not startable"
		return 0
	fi
	state="$(dom_state "$SOURCE_URI" "$BMPROBE_DOMAIN")"
	log "   EVIDENCE: probe domain $BMPROBE_DOMAIN is '$state' on a throwaway 64M disk"

	# The qdev path of the disk's backend, which is what HMP qemu-io needs.
	# The alias is libvirt's own, so it is read back rather than guessed.
	alias="$(virsh_uri "$SOURCE_URI" dumpxml "$BMPROBE_DOMAIN" 2>/dev/null |
		sed -n "/<target dev='vda'/,/<\/disk>/p" |
		sed -n "s/.*<alias name='\([^']*\)'.*/\1/p" | head -1)"
	if [ -z "$alias" ]; then
		warn "SKIP 4e: could not read the disk's device alias, so writes cannot be injected"
		results_row "$CSV" "$sc" bitmap-chain "" "" "" "" "" "" "SKIP no disk alias"
		return 0
	fi
	BMPROBE_QDEV="/machine/peripheral/${alias}/virtio-backend"

	# 1. a checkpoint, whose bitmap goes into the file that is live now.
	run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "cat > '${dir}/${BMPROBE_PREFIX}-cpt.xml' <<'BMPROBE_CPT_EOF'
<domaincheckpoint><name>${BMPROBE_PREFIX}-cpt1</name><disks><disk name='vda' checkpoint='bitmap'/></disks></domaincheckpoint>
BMPROBE_CPT_EOF" >/dev/null 2>&1 || true
	if ! out="$(virsh_uri "$SOURCE_URI" checkpoint-create "$BMPROBE_DOMAIN" --xmlfile "${dir}/${BMPROBE_PREFIX}-cpt.xml" 2>&1)"; then
		warn "SKIP 4e: this libvirt would not create a checkpoint on the probe domain: $out"
		results_row "$CSV" "$sc" bitmap-chain "" "" "" "" "" "" "SKIP checkpoint not creatable on probe"
		return 0
	fi
	log "   EVIDENCE: checkpoint ${BMPROBE_PREFIX}-cpt1 created; its bitmap is in $disk"

	# 2. WRITE A, into the file the checkpoint's bitmap lives in -- the one
	#    the blockpull in step 5 will remove from the chain. This is the
	#    data whose survival the whole sub-test is about.
	bmprobe_write 0
	if [ "$(bmprobe_cpt1_bytes)" != "4194304" ]; then
		warn "SKIP 4e: could not dirty the probe disk through the monitor (bitmap reads $(bmprobe_cpt1_bytes) bytes, wanted 4194304); with no writes recorded there is nothing for a lost bitmap to lose and this sub-test would assert nothing"
		results_row "$CSV" "$sc" bitmap-chain "" "" "" "" "" "" "SKIP writes not injectable"
		return 0
	fi
	log "   EVIDENCE: WRITE A dirtied [0,4M) while $disk was live; bitmap holds 4M"

	# 3. an external snapshot, which makes an overlay live and pushes the
	#    bitmap's file down into the backing chain -- still reachable.
	if ! out="$(virsh_uri "$SOURCE_URI" snapshot-create-as --domain "$BMPROBE_DOMAIN" --name "${BMPROBE_PREFIX}-snap" --disk-only --atomic 2>&1)"; then
		warn "SKIP 4e: could not take an external snapshot of the probe domain: $out"
		results_row "$CSV" "$sc" bitmap-chain "" "" "" "" "" "" "SKIP snapshot not creatable on probe"
		return 0
	fi
	log "   EVIDENCE: live disk is now $(disk_source_path "$SOURCE_URI" "$BMPROBE_DOMAIN" vda), backed by $disk"

	# 4. WRITE B, which lands on the overlay instead. The chain now holds
	#    two fragments of the same bitmap, 4M in each.
	bmprobe_write 33554432
	before="$(bmprobe_cpt1_bytes)"
	if [ "$before" != "8388608" ]; then
		warn "SKIP 4e: the chain holds $before dirty bytes after the second write, wanted 8388608, so the two fragments this sub-test compares were never set up"
		results_row "$CSV" "$sc" bitmap-chain "" "" "" "" "" "" "SKIP two-fragment setup failed"
		return 0
	fi
	log "   EVIDENCE: WRITE B dirtied [32M,36M) on the overlay; the chain now holds 8M across two fragments"

	# 5. THE CONTROL. The same request made here, while both fragments are
	#    reachable, must be ACCEPTED -- otherwise a later refusal says
	#    nothing about bitmaps and everything about the request. The first
	#    version of this sub-test had no control, put `incremental` in the
	#    wrong place, and recorded a schema rejection as a PASS.
	bmprobe_backup_xml "${dir}/${BMPROBE_PREFIX}-ctl.xml" "${dir}/${BMPROBE_PREFIX}-scratch1.qcow2" "$BMPROBE_PORT"
	if ! out="$(virsh_uri "$SOURCE_URI" backup-begin "$BMPROBE_DOMAIN" --backupxml "${dir}/${BMPROBE_PREFIX}-ctl.xml" 2>&1)"; then
		warn "SKIP 4e: the CONTROL incremental was refused while both bitmap fragments were reachable, so this probe cannot tell a lost bitmap from a request this libvirt will not accept: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)"
		results_row "$CSV" "$sc" bitmap-chain "" "" "" "" "" "" "SKIP control incremental refused"
		return 0
	fi
	log "   EVIDENCE: CONTROL -- an incremental against cpt1 is accepted while the chain is intact"
	virsh_uri "$SOURCE_URI" domjobabort "$BMPROBE_DOMAIN" >/dev/null 2>&1 || true
	run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "rm -f '${dir}/${BMPROBE_PREFIX}-scratch1.qcow2'" >/dev/null 2>&1 || true

	# 6. blockpull, which flattens the backing file INTO the overlay and
	#    drops it from the chain, taking its copy of the bitmap with it.
	#
	#    Retried: the control's backup job was aborted rather than waited
	#    out, and libvirt refuses a block job while another is winding down.
	#    Retrying is locale-safe where reading `domjobinfo` would not be.
	rc=1
	for i in 1 2 3 4 5; do
		if out="$(virsh_uri "$SOURCE_URI" blockpull "$BMPROBE_DOMAIN" vda --wait --verbose 2>&1)"; then
			rc=0
			break
		fi
		sleep 2
	done
	if [ "$rc" != 0 ]; then
		warn "SKIP 4e: blockpull did not complete on the probe domain, so the chain was never collapsed and the probe would prove nothing: $out"
		results_row "$CSV" "$sc" bitmap-chain "" "" "" "" "" "" "SKIP blockpull did not complete"
		return 0
	fi
	log "   EVIDENCE: after blockpull the chain is $(disk_source_path "$SOURCE_URI" "$BMPROBE_DOMAIN" vda) with no backing file -- WRITE A's layer is gone"

	# 7. THE QUESTION, and it is not "did libvirt refuse".
	#
	#    libvirt is SPECIFIED to merge, not to refuse: on block-pull
	#    completion qemuBlockJobProcessEventCompletedPullBitmaps() merges
	#    every removed layer's fragment into the survivor, and it does so
	#    BEFORE the chain is torn down. qemu contributes nothing here --
	#    block/stream.c has no bitmap code at all -- so the merge is the
	#    only thing standing between a flattened chain and an incremental
	#    that silently misses WRITE A.
	#
	#    Hence the assertion: the surviving bitmap must still account for
	#    BOTH writes. A total that shrank to 4M would mean the next
	#    incremental copies [32M,36M) and quietly skips [0,4M) -- success
	#    reported, data lost, nothing for vmsync to catch.
	after="$(bmprobe_cpt1_bytes)"
	log "   EVIDENCE: bitmap held $before bytes across the chain before the pull, $after after it"
	req="$(run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "cat '${dir}/${BMPROBE_PREFIX}-backup.xml'" 2>/dev/null || true)"
	if [ "$after" = "8388608" ]; then ok=0; else ok=1; fi
	fo_check "$sc" "a flattened backing chain keeps every fragment of the checkpoint bitmap" "$ok" \
		"the bitmap lost ${before}->${after} bytes when blockpull removed WRITE A's layer. libvirt did not merge the removed fragment, so the next incremental backup SUCCEEDS while silently omitting data written before the snapshot. There is no error for vmsync to key on"

	# 8. The same question asked the way a backup client experiences it,
	#    when the host has nbdinfo to ask it with. Reported, not asserted:
	#    step 7 already decided the verdict from the bitmap itself, and
	#    nbdinfo is not installed everywhere.
	bmprobe_backup_xml "${dir}/${BMPROBE_PREFIX}-backup.xml" "${dir}/${BMPROBE_PREFIX}-scratch2.qcow2" "$BMPROBE_PORT2"
	log "   EVIDENCE: request XML: $(printf '%s' "$req" | tr -s '\n\t ' ' ')"
	rc=0
	out="$(virsh_uri "$SOURCE_URI" backup-begin "$BMPROBE_DOMAIN" --backupxml "${dir}/${BMPROBE_PREFIX}-backup.xml" 2>&1)" || rc=$?
	log "   EVIDENCE: post-pull backup-begin rc=$rc$([ "$rc" != 0 ] && printf ', libvirt said: %s' "$(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300)")"
	if [ "$rc" = 0 ]; then
		live="$(virsh_uri "$SOURCE_URI" backup-dumpxml "$BMPROBE_DOMAIN" 2>&1 || true)"
		log "   EVIDENCE: libvirt's own view of the job: $(printf '%s' "$live" | tr -s '\n\t ' ' ' | cut -c1-300)"
		if command -v nbdinfo >/dev/null 2>&1; then
			log "   EVIDENCE: extents a backup client would copy:$(nbdinfo \
				--map=qemu:dirty-bitmap:backup-vda \
				"nbd://127.0.0.1:${BMPROBE_PORT2}/vda" 2>/dev/null |
				awk '$3=="1"{printf " [%d,%d)", $1, $1+$2}')"
		fi
		virsh_uri "$SOURCE_URI" domjobabort "$BMPROBE_DOMAIN" >/dev/null 2>&1 || true
	fi
	return 0
}

# --- Stage 5: DefineDomain redefine/rollback coverage -----------------------
#
# libvirtsync.DefineDomain is now the SOLE place vmsync ever undefines or
# redefines the target domain -- this session's -reinit fix deliberately
# removed -reinit's own early undefine specifically so DefineDomain's own
# capture-XML/undefine/redefine/rollback-on-failure sequence would be the
# only thing relied on -- and, before this stage, nothing exercised it. Two
# sub-tests, run back to back under the "define" stage:
#
#   5a (reliable): a real UUID collision, forcing vmsync's documented
#   stripped-UUID retry branch. Scored pass/fail.
#
#   5b (deterministic): one sync run with vmsync's own -test=failure-define,
#   which corrupts the document handed to DomainDefineXML so libvirt refuses
#   the redefine, to check that DefineDomain's rollback genuinely restores
#   the target's prior definition. Scored pass/fail.
#
#   The failure is injected by vmsync itself rather than forced from outside
#   with a timed iptables rule on TARGET_HOST. See
#   stage_define_domain_rollback's own comment for why an external disruption
#   cannot work and why it can report the opposite of the truth.
#
# Not part of the default --stages list (see usage()): both halves are
# deliberate failure injection rather than measurement, and 5a briefly
# defines a throwaway domain on the target. Neither touches host-level
# networking, and neither is more destructive to the target VM than -reinit
# already is -- but run them against the same fully disposable test host this
# whole harness already requires (see the SAFETY note at the top of this
# file).

# domain_definition_xml URI DOMAIN -> prints DOMAIN's current XML, or
# nothing (empty string, exit 0) when it doesn't exist at all -- callers
# that need to tell "genuinely undefined" apart from "query failed" should
# check domain_exists first.
# --inactive, matching the DOMAIN_XML_INACTIVE that DefineDomain itself
# captures and would restore. Without it the two agree only because the target
# happens to be shut off whenever this is called -- correct by accident, and
# silently wrong the first time it is called on a running domain.
domain_definition_xml() {
        virsh_uri "$1" dumpxml --inactive "$2" 2>/dev/null
}

# domain_definition_body URI DOMAIN -> DOMAIN's inactive XML with the
# <metadata> element removed.
#
# This is what stage 5b compares, and the reason is that the previous raw
# comparison had become a guaranteed false failure. vmsync records
# replica_written_at on the TARGET domain after the copy and BEFORE
# DefineDomain runs (cmd/vmsync/main.go), deliberately -- F2 exists so that a
# run which wrote bytes and then failed still says so, which is what keeps
# the next run's out-of-band-write check from wedging. So on a
# -test=failure-define run the target's metadata legitimately changes between
# a "before" snapshot taken outside vmsync and the state DefineDomain
# captures and correctly rolls back to. The rollback was right; the assertion
# was comparing against a document that no longer existed.
#
# Removing the whole element rather than just vmsync's namespaced child: the
# child is nested and namespace-prefixed, which is real XML surgery in awk,
# while the whole element is two unambiguous lines. What that gives up is
# noticing another tool's metadata disappearing across a rollback -- which
# cannot happen here, since the harness requires a dedicated disposable
# target that only vmsync manages. The assertion this leaves is the one 5b
# actually cares about: the domain DEFINITION -- disks, devices, uuid, name
# -- is what makes a promoted replica boot correctly, and vmsync rewrites its
# own metadata on every run regardless.
#
# Handles both <metadata>...</metadata> and a self-closing <metadata/>, since
# an empty element before the run and a populated one after it would
# otherwise differ by that very line.
# DEFINE_REQUIRED_META_FIELDS: the vmsync metadata fields
# libvirtsync.UpdateSyncMetadata sets UNCONDITIONALLY on every target replica.
#
# A literal list rather than one derived from vmsync's own output, for the
# same reason cmd/vmsync-agent's flag-vocabulary test keeps one: deriving both
# sides from the same source would prove nothing. A field dropped from vmsync
# without being dropped here is exactly what should fail.
#
# Deliberately excludes the conditional ones. replication_role,
# source_stopped_at_sync and replica_written_at are each set or removed
# depending on the run, so requiring them outright would make this stage fail
# on a state that is perfectly correct.
DEFINE_REQUIRED_META_FIELDS="last_checkpoint last_sync_timestamp failure_count replica_source checkpoint_at"

# vmsync_meta_snapshot URI DOMAIN -> "field=value" lines for every field 5c
# cares about, present or not.
#
# Absent fields are emitted with an empty value rather than skipped, so a
# field that DISAPPEARS between two snapshots is a visible change rather than
# a shorter list.
vmsync_meta_snapshot() {
	local uri="$1" domain="$2" f
	for f in $DEFINE_REQUIRED_META_FIELDS replication_role replica_written_at; do
		printf '%s=%s\n' "$f" "$(vmsync_meta_field "$uri" "$domain" "$f")"
	done
}

# meta_snapshot_field SNAPSHOT FIELD -> that field's value out of a snapshot.
meta_snapshot_field() {
	printf '%s\n' "$1" | sed -n "s/^${2}=//p" | head -1
}

domain_definition_body() {
        domain_definition_xml "$1" "$2" | awk '
                /^[[:space:]]*<metadata[[:space:]]*\/>[[:space:]]*$/ { next }
                /^[[:space:]]*<metadata>[[:space:]]*$/ { skip = 1 }
                skip != 1 { print }
                /^[[:space:]]*<\/metadata>[[:space:]]*$/ { skip = 0 }
        '
}

stage_define_domain_uuid_collision() {
        log "--- Stage 5a: DefineDomain uuid-collision retry ---"

        if [ "$DRY_RUN" != yes ]; then
                stage_needs_target_shutoff "$CSV" define-precondition "stage define (5a)" || return 0
        fi

        bench_sync define-uuid-collision baseline -reinit
        if [ "$RUN_RC" != 0 ] && [ "$DRY_RUN" != yes ]; then
                warn "baseline full sync for DefineDomain uuid-collision testing failed (see $RUN_LOG) -- aborting stage 5a$(bench_sync_hint)"
                return 1
        fi

        if [ "$DRY_RUN" = yes ]; then
                bench_sync define-uuid-collision trigger -reinit
                return 0
        fi

        local src_uuid target_uuid_before
        src_uuid="$(domain_uuid "$SOURCE_URI" "$SOURCE_DOMAIN")" || { warn "could not read source domain UUID via $SOURCE_URI${src_uuid:+: $src_uuid}"; return 1; }
        target_uuid_before="$(domain_uuid "$TARGET_URI" "$TARGET_DOMAIN")" || { warn "could not read target domain UUID via $TARGET_URI${target_uuid_before:+: $target_uuid_before}"; return 1; }
        [ "$target_uuid_before" = "$src_uuid" ] || warn "target UUID ($target_uuid_before) doesn't match source UUID ($src_uuid) right after a fresh -reinit baseline -- unexpected, but continuing"

        # The target replica ($TARGET_DOMAIN) itself is still defined at this
        # point, holding $src_uuid -- that's the baseline sync's own normal,
        # correct behavior. Defining the throwaway domain below with that
        # same UUID would collide with $TARGET_DOMAIN itself (not some
        # unrelated stray domain), since libvirt never allows two domains on
        # the same host to share a UUID. Undefining $TARGET_DOMAIN first
        # frees the UUID for the throwaway domain to claim instead, so the
        # later "trigger" run's own DefineDomain -- which finds no existing
        # $TARGET_DOMAIN to undefine, and goes straight to redefining it with
        # $src_uuid -- collides against the throwaway domain exactly the way
        # a real, independent stray domain squatting on the UUID would.
        # --keep-nvram matches DefineDomain's own DOMAIN_UNDEFINE_KEEP_NVRAM
        # (see libvirt.go) so this doesn't delete a UEFI/OVMF target's real
        # varstore file.
        log "undefining target domain '$TARGET_DOMAIN' to free its uuid for the throwaway collision domain"
        virsh_uri "$TARGET_URI" undefine "$TARGET_DOMAIN" --keep-nvram >/dev/null \
                || { warn "could not undefine target domain '$TARGET_DOMAIN' to free its uuid for the collision test -- aborting stage 5a"; return 1; }

        local collision_name="vmsync-bench-uuid-collision-$$"
        log "defining throwaway domain '$collision_name' on target reusing source UUID $src_uuid"
        printf '%s\n' \
                "<domain type='qemu'>" \
                "  <name>${collision_name}</name>" \
                "  <uuid>${src_uuid}</uuid>" \
                "  <memory unit='KiB'>65536</memory>" \
                "  <os><type arch='x86_64'>hvm</type></os>" \
                "  <devices></devices>" \
                "</domain>" \
                | virsh_uri "$TARGET_URI" define /dev/stdin >/dev/null \
                || { warn "failed to define throwaway uuid-collision domain '$collision_name' on target -- aborting stage 5a"; return 1; }

        bench_sync define-uuid-collision trigger -reinit

        local pass=yes reason="" target_uuid_after=""
        if [ "$RUN_RC" != 0 ]; then
                pass=no
                reason="vmsync failed (exit=$RUN_RC) instead of falling back past the uuid collision"
        else
                if target_uuid_after="$(domain_uuid "$TARGET_URI" "$TARGET_DOMAIN")"; then
                        [ "$target_uuid_after" != "$src_uuid" ] || { pass=no; reason="target UUID unchanged ($target_uuid_after) -- the uuid-collision fallback does not appear to have been exercised"; }
                else
                        pass=no
                        reason="could not read target UUID after the run${target_uuid_after:+: $target_uuid_after}"
                fi
        fi

        if [ "$pass" = yes ]; then
                log "   PASS: DefineDomain survived a real UUID collision via its stripped-UUID retry (new target uuid=$target_uuid_after)"
                results_row "$CSV" define-uuid-collision result 0 "" "" "" "" "" "PASS uuid-fallback retry succeeded"
        else
                warn "FAIL: $reason -- see $RUN_LOG"
                results_row "$CSV" define-uuid-collision result 1 "" "" "" "" "" "FAIL $reason"
        fi

        log "removing throwaway uuid-collision domain '$collision_name'"
        virsh_uri "$TARGET_URI" undefine "$collision_name" >/dev/null 2>&1 \
                || warn "could not undefine throwaway domain '$collision_name' on target -- remove it by hand: virsh -c $TARGET_URI undefine $collision_name"
        return 0
}

# Stage 5b: DefineDomain's rollback-on-failure.
#
# vmsync injects the failure itself, via -test=failure-define. That corrupts
# the document handed to DomainDefineXML rather than skipping the call, so
# libvirt genuinely refuses it and the rollback runs against the state a real
# rejection leaves behind. No timing, no background process, no firewall rules
# on anybody's hypervisor.
#
# Forcing the failure from outside -- watching the log for the undefine and
# then cutting SSH to the target with an iptables rule -- cannot work, for two
# independent reasons:
#
#   - The window runs from UndefineFlags returning to DomainDefineXML being
#     called, and holds no I/O at all -- rename, strip uuid, rewrite disk
#     paths, splice metadata, all in memory, over in about a millisecond.
#     The harness would need up to 200ms of poll latency plus a fresh SSH
#     handshake to get its rule in place: two orders of magnitude late, every
#     run.
#   - Landing it would be worse. The rollback restores over the SAME libvirt
#     connection the disruption severs, so a perfectly timed hit necessarily
#     kills the recovery being tested. No PASS is reachable.
#
# It would also report PASS wrongly: a rule landing slightly EARLY kills the
# undefine instead, which returns before the rollback closure is even
# constructed -- leaving a non-zero exit and an unchanged definition, which is
# exactly what a successful rollback looks like from outside.
#
# The verdict reads vmsync's own log rather than inferring from the exit code,
# because "the rollback restored it" and "nothing was ever undefined" are
# indistinguishable from the outside.
stage_define_domain_rollback() {
        log "--- Stage 5b: DefineDomain rollback-on-failure ---"

        if [ "$DRY_RUN" = yes ]; then
                bench_sync define-rollback baseline -reinit
                bench_sync define-rollback trigger -reinit "-test=$VMSYNC_TEST_FAILURE_DEFINE"
                results_row "$CSV" define-rollback result DRYRUN "" "" "" "" "" "SKIP dry run"
                # Called even here, so --dry-run lists every check this stage
                # would perform rather than silently omitting 5c.
                define_metadata_subtest "" ""
                return 0
        fi

        stage_needs_target_shutoff "$CSV" define-precondition "stage define (5b)" || return 0

        bench_sync define-rollback baseline -reinit
        if [ "$RUN_RC" != 0 ]; then
                warn "baseline full sync for DefineDomain rollback testing failed (see $RUN_LOG) -- aborting stage 5b$(bench_sync_hint)"
                return 1
        fi

        # Captured the same way DefineDomain captures it (DOMAIN_XML_INACTIVE),
        # so "restored to what it was" compares the same document vmsync
        # actually saved and would put back -- minus the <metadata> element,
        # which vmsync legitimately rewrites mid-run and which therefore
        # cannot be part of this assertion. See domain_definition_body for the
        # full reasoning; comparing the raw dumps made this a guaranteed false
        # failure from the moment replica_written_at was added.
        local xml_before
        xml_before="$(domain_definition_body "$TARGET_URI" "$TARGET_DOMAIN")"
        [ -n "$xml_before" ] || { warn "could not capture target domain XML before the rollback test -- aborting stage 5b"; return 1; }

        # Captured here, in 5b's window, because 5c has to compare the state
        # BEFORE the failed define against the state immediately after the
        # rollback -- and 5b's own heal at the end of this function rewrites
        # the metadata, so a check run afterwards could never see it.
        local meta_before
        meta_before="$(vmsync_meta_snapshot "$TARGET_URI" "$TARGET_DOMAIN")"

        # The target must already exist for this to test anything: DefineDomain
        # only undefines, and therefore only has something to roll back to,
        # when it does. The baseline above is what guarantees that.
        bench_sync define-rollback trigger -reinit "-test=$VMSYNC_TEST_FAILURE_DEFINE"

        local rolled_back=no undefine_failed=no
        grep -q "restored target domain to its previous definition" "$RUN_LOG" 2>/dev/null && rolled_back=yes
        grep -q "undefine existing target domain" "$RUN_LOG" 2>/dev/null && undefine_failed=yes

        local xml_after
        xml_after="$(domain_definition_body "$TARGET_URI" "$TARGET_DOMAIN")"

        # 5c, run here for the timing reason above. Its verdict is recorded
        # under its own scenario name, so stripping <metadata> out of 5b's
        # comparison cannot quietly take vmsync's metadata out of the stage's
        # coverage along with it.
        define_metadata_subtest "$meta_before" "$(vmsync_meta_snapshot "$TARGET_URI" "$TARGET_DOMAIN")"

        if [ "$RUN_RC" = 0 ]; then
                warn "FAIL: -test=$VMSYNC_TEST_FAILURE_DEFINE was passed but the run still exited 0 -- the injected failure did not take effect. Is $VMSYNC_BIN old enough not to know the flag? See $RUN_LOG"
                results_row "$CSV" define-rollback result 1 "" "" "" "" "" "FAIL injected failure did not take effect"
        elif [ "$undefine_failed" = yes ]; then
                warn "FAIL: the run failed at the UNDEFINE, before the injected redefine failure -- the rollback path was never reached (see $RUN_LOG)"
                results_row "$CSV" define-rollback result 1 "" "" "" "" "" "FAIL failed at the undefine not the redefine"
        elif [ "$rolled_back" != yes ]; then
                # Distinguished from the cases below because "the redefine
                # failed and nothing tried to restore" and "it restored the
                # wrong thing" are different bugs with different fixes.
                warn "FAIL: the redefine failed as instructed, but vmsync never reported restoring the previous definition -- the rollback did not run (see $RUN_LOG)"
                results_row "$CSV" define-rollback result 1 "" "" "" "" "" "FAIL rollback never ran"
        elif [ -z "$xml_after" ]; then
                warn "FAIL: vmsync reported rolling back, but the target domain is gone/undefined -- the restore did not take (see $RUN_LOG)"
                results_row "$CSV" define-rollback result 1 "" "" "" "" "" "FAIL target left undefined after a reported rollback"
        elif [ "$xml_after" = "$xml_before" ]; then
                log "   PASS: the redefine failed, the rollback ran, and the target's definition matches what it was before"
                results_row "$CSV" define-rollback result 0 "" "" "" "" "" "PASS rollback restored prior definition"
        else
                # Save both documents and show the difference rather than
                # telling the operator to "diff the two dumps by hand" -- there
                # was nothing on disk to diff, so that instruction cost a whole
                # extra run to act on. Whatever survives the metadata strip is
                # a genuine finding and worth reading immediately.
                local before_file="$RUN_DIR/logs/define-rollback.xml-before"
                local after_file="$RUN_DIR/logs/define-rollback.xml-after"
                printf '%s\n' "$xml_before" >"$before_file"
                printf '%s\n' "$xml_after" >"$after_file"
                warn "FAIL: the rollback ran but the target's definition differs from what it was before -- it did not fully restore it. This is the failure mode that matters, because a replica defined from a half-restored document is one that boots wrong on the day it is promoted (see $RUN_LOG)"
                if command -v diff >/dev/null 2>&1; then
                        warn "the difference (vmsync's own <metadata> already excluded), before -> after:"
                        diff -u "$before_file" "$after_file" | head -40 >&2 || true
                else
                        warn "dumps saved for comparison: $before_file and $after_file"
                fi
                results_row "$CSV" define-rollback result 1 "" "" "" "" "" "FAIL target definition differs from before the run"
        fi

        # The trigger run reinitialised the disks and then failed before
        # recording any metadata, so the replica is left with fresh disks and
        # the OLD definition -- consistent, but with no checkpoint bookkeeping.
        # Heal it, so a later stage in the same --stages list does not inherit
        # a target that looks synced and is not.
        heal_target define-rollback heal "$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$TAMPER_DISK_DEV")"
        return 0
}

# define_metadata_subtest BEFORE AFTER -- Stage 5c: vmsync's own metadata must
# survive a rolled-back redefine.
#
# This exists because 5b deliberately stops looking at it. 5b compares the
# domain DEFINITION with <metadata> stripped out, since vmsync rewrites its
# own metadata mid-run and comparing it raw made 5b a guaranteed false
# failure. But "not part of 5b's comparison" must not become "not tested at
# all": the whole point of the rollback is that a failed redefine leaves the
# replica exactly as usable as it was, and a replica whose vmsync metadata was
# wiped is NOT usable -- the next sync cannot find its checkpoint, and
# promotion has no record of what this domain is or what it was replicating.
#
# Four assertions, in the order their failures would matter:
#
#   1. The block still exists at all. The coarsest form of "the rollback did
#      not delete it", and the one that would bite hardest.
#   2. Every unconditionally-set field is still present.
#   3. Those fields are UNCHANGED. This is the sharp one: they are written
#      through DefineDomain, which 5b just made fail, so a run that committed
#      them anyway would mean the failure was not atomic.
#   4. replica_written_at is present, and is allowed to differ. vmsync records
#      it BEFORE DefineDomain precisely so a run that wrote bytes and then
#      failed still says so (F2) -- so a new value here is correct, and its
#      ABSENCE would be the bug.
define_metadata_subtest() {
	local before="$1" after="$2" field bval aval
	local failures=0 details=""

	log "--- Stage 5c: vmsync metadata must survive the rolled-back redefine ---"

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" define-metadata result DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	# The baseline sync must have produced metadata in the first place, or
	# every assertion below passes vacuously against two empty snapshots.
	for field in $DEFINE_REQUIRED_META_FIELDS; do
		if [ -z "$(meta_snapshot_field "$before" "$field")" ]; then
			warn "SKIP 5c: the baseline sync left no $field on the target, so there is no metadata whose survival could be tested. Check the baseline in $RUN_LOG"
			results_row "$CSV" define-metadata result "" "" "" "" "" "" "SKIP no baseline metadata to test"
			return 0
		fi
	done

	if ! has_vmsync_metadata "$TARGET_URI" "$TARGET_DOMAIN"; then
		warn "FAIL: the rollback left the target with NO vmsync metadata at all. The domain definition may be restored, but the replica is unusable: the next sync cannot find its checkpoint and a promotion has no record of what it was replicating. See $RUN_LOG"
		results_row "$CSV" define-metadata result 1 "" "" "" "" "" "FAIL vmsync metadata deleted by the rollback"
		return 0
	fi

	for field in $DEFINE_REQUIRED_META_FIELDS; do
		bval="$(meta_snapshot_field "$before" "$field")"
		aval="$(meta_snapshot_field "$after" "$field")"
		if [ -z "$aval" ]; then
			failures=$((failures + 1))
			details="${details}${details:+; }$field disappeared"
		elif [ "$aval" != "$bval" ]; then
			# Written through DefineDomain, which failed -- so a changed
			# value means the failed define committed part of its work.
			failures=$((failures + 1))
			details="${details}${details:+; }$field changed from '$bval' to '$aval' although the redefine failed"
		fi
	done

	# Present, not unchanged: a new timestamp here is the correct outcome.
	if [ -z "$(meta_snapshot_field "$after" replica_written_at)" ]; then
		failures=$((failures + 1))
		details="${details}${details:+; }replica_written_at is absent although this run wrote the replica disks -- the next run's out-of-band-write check may now refuse it"
	fi

	if [ "$failures" = 0 ]; then
		log "   PASS: vmsync's metadata survived the rollback intact (${DEFINE_REQUIRED_META_FIELDS// /, } unchanged, replica_written_at recorded)"
		results_row "$CSV" define-metadata result 0 "" "" "" "" "" "PASS vmsync metadata intact after rollback"
	else
		warn "FAIL: $failures problem(s) with vmsync's metadata after the rollback -- ${details}. See $RUN_LOG"
		results_row "$CSV" define-metadata result 1 "" "" "" "" "" "FAIL ${details//,/;}"
	fi
}

# Stage 5d: a snapshot on the replica.
#
# THE CLAIM: a target that DefineDomain will refuse to redefine is refused at the
# START of a run, before anything is copied or set aside, and -force-clean is
# the verb that clears it.
#
# DefineDomain refuses a target that has a snapshot (or a managed save image),
# and it runs last. Asked only there, every sync copies and commits before it
# fails, and a -reinit sets the replica aside and copies the whole VM before it
# fails -- which -reinit-after-failures then repeats at every run, one more
# full-size aside each time.
#
# An EXTERNAL snapshot, because that is the kind nothing else catches. It leaves
# the replica's disk file alone and only points the definition at a new overlay,
# so the out-of-band-write check has nothing to see. An internal one writes into
# the disk file and is refused by that check already.
#
# ON THE REPLICA, which is the bench's own, and never on the source. The overlay
# files are removed on the way out, and so is the snapshot's record if a check
# stood down before -force-clean could remove it.
stage_define_domain_snapshot() {
	local sc=define-snapshot snap=vmsync-bench-replica-snap
	local ok out before overlays chain asides f

	log "--- Stage 5d: a snapshot on the replica ---"
	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" "$sc" result DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi
	stage_needs_target_shutoff "$CSV" define-precondition "stage define (5d)" || return 0

	bench_sync "$sc" baseline
	if ! bench_sync_ok; then
		ungraded_row "$sc" "a sync is refused before it copies anything" SKIP "the baseline sync failed, so a refusal below would prove nothing. $(log_reason "$RUN_LOG")"
		return 0
	fi

	before="$(target_disk_paths)"
	if ! out="$(virsh_uri "$TARGET_URI" snapshot-create-as --domain "$TARGET_DOMAIN" --name "$snap" --disk-only --atomic 2>&1)"; then
		ungraded_row "$sc" "a sync is refused before it copies anything" SKIP "could not snapshot $TARGET_DOMAIN: $(printf '%s' "$out" | tr '\n,' ' ;' | cut -c1-200)"
		return 0
	fi
	# What the definition names now and did not before: the overlays libvirt
	# made, which are this stage's to delete.
	overlays="$(target_disk_paths | grep -vxF -f <(printf '%s\n' "$before") || true)"
	chain="$(vmsync_checkpoint_count "$SOURCE_URI" "$SOURCE_DOMAIN")"
	asides="$(define_snapshot_asides "$before")"

	# -reinit-after-failures=1, so that a refusal counted as a failure shows:
	# the very next run would then be a forced rebuild.
	bench_sync "$sc" refused -reinit-after-failures=1
	ok=1
	if [ "$RUN_RC" != 0 ] && grep_q 'cannot be redefined as it stands' "$RUN_LOG" &&
		! grep_q -E 'starting (incremental|full) pull backup' "$RUN_LOG"; then ok=0; fi
	fo_check "$sc" "a sync is refused before it copies anything" "$ok" \
		"exit $RUN_RC. A snapshot on the replica has to stop the run at its start: met at the final redefine, every run copies and commits first. $(log_reason "$RUN_LOG")"
	if [ "$(vmsync_checkpoint_count "$SOURCE_URI" "$SOURCE_DOMAIN")" = "$chain" ]; then ok=0; else ok=1; fi
	fo_check "$sc" "and the source's checkpoint chain did not move" "$ok" \
		"the source had $chain vmsync checkpoint(s) before the refused run and has $(vmsync_checkpoint_count "$SOURCE_URI" "$SOURCE_DOMAIN") after it"
	case "$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" failure_count)" in
	'' | 0) ok=0 ;;
	*) ok=1 ;;
	esac
	fo_check "$sc" "and the refusal is not counted as a failure" "$ok" \
		"failure_count is $(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" failure_count). Counted, it forces a rebuild that the same snapshot refuses, and a full copy once the snapshot is gone"

	bench_sync "$sc" refused-reinit -reinit
	ok=1
	if [ "$RUN_RC" != 0 ] && grep_q 'cannot be redefined as it stands' "$RUN_LOG" &&
		[ "$(define_snapshot_asides "$before")" = "$asides" ] &&
		[ -z "$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replica_incomplete)" ]; then ok=0; fi
	fo_check "$sc" "a -reinit is refused too, with nothing set aside" "$ok" \
		"exit $RUN_RC, $(define_snapshot_asides "$before") aside(s) where there were $asides, replica_incomplete='$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replica_incomplete)'. A rebuild that fails at the redefine has already displaced the replica and marked it incomplete. $(log_reason "$RUN_LOG")"

	bench_sync "$sc" force-clean -force-clean
	ok=1
	if bench_sync_ok && [ -z "$(virsh_uri "$TARGET_URI" snapshot-list "$TARGET_DOMAIN" --name 2>/dev/null | tr -d '[:space:]')" ]; then ok=0; fi
	fo_check "$sc" "-force-clean removes the replica with its snapshot and rebuilds it" "$ok" \
		"exit $RUN_RC. It is the verb for a target whose definition is the obstacle, and nothing else in vmsync clears this one. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
	if grep_q 'removed definition named disk files' "$RUN_LOG"; then ok=0; else ok=1; fi
	fo_check "$sc" "and names the overlay it leaves on the target" "$ok" \
		"nothing in $RUN_LOG names the snapshot's overlay, and the definition that pointed at it is gone, so nothing will ever name it again"

	bench_sync "$sc" after
	if bench_sync_ok && grep_q 'starting incremental pull backup' "$RUN_LOG"; then ok=0; else ok=1; fi
	fo_check "$sc" "and the next sync is incremental" "$ok" \
		"exit $RUN_RC. $(log_reason "$RUN_LOG")"

	# The way out, whatever happened above. A record -force-clean did not
	# remove is dropped, and one ordinary sync puts the definition back on the
	# replica's own files before the overlays it named are deleted.
	if [ -n "$(virsh_uri "$TARGET_URI" snapshot-list "$TARGET_DOMAIN" --name 2>/dev/null | tr -d '[:space:]')" ]; then
		virsh_uri "$TARGET_URI" snapshot-delete "$TARGET_DOMAIN" "$snap" --metadata >/dev/null 2>&1 || true
		bench_sync "$sc" heal
	fi
	while read -r f; do
		[ -n "$f" ] || continue
		# </dev/null: ssh reads stdin, which here is the rest of the list.
		ssh_host_cmd "$TARGET_HOST" "rm -f '$f'" </dev/null >/dev/null 2>&1 || true
	done <<<"$overlays"
	sweep_replaced_disks
	return 0
}

# define_snapshot_asides PATHS -- how many displaced sets sit beside the given
# replica disk paths, one path a line.
define_snapshot_asides() {
	local path n=0 count
	while read -r path; do
		[ -n "$path" ] || continue
		# </dev/null: ssh reads stdin, which here is the rest of the list.
		count="$(ssh_host_cmd "$TARGET_HOST" "ls -d '${path}'.vmsync-replaced-* 2>/dev/null | wc -l" </dev/null 2>/dev/null | tr -d '[:space:]')"
		n=$((n + ${count:-0}))
	done <<<"$1"
	printf '%s\n' "$n"
}

stage_define_domain() {
        log "=== Stage 5: DefineDomain redefine/rollback coverage ==="
        stage_define_domain_uuid_collision
        stage_define_domain_rollback
        stage_define_domain_snapshot
        return 0
}

# --- Stage 6: failover (promotion, fencing, the way back) ---------------------

# The DR path had no real-life coverage at all before this stage: promotion,
# the fence a promotion arms, and the role changes that undo both are the
# highest-stakes code in vmsync and were exercised only by unit tests.
#
# Everything here is deliberately POWER-NEUTRAL and DIRECTION-NEUTRAL. It
# never stops a domain and never reverses a pair -- the target is promoted,
# inspected, and put back to `target` with a fresh sync, ending exactly where
# it started. The genuinely invasive half of the DR path (shutting the source
# down, inverting the pair) is Stage 7, separately opt-in, because those
# change state this harness otherwise never touches.
#
# NOT in the default stage list, for one specific reason: an interrupted run
# can leave the target `promoted`, and that makes every subsequent sync fail
# until somebody clears it with -update-role=target. That is a worse thing to
# leave behind than any other stage does, so it is opt-in even though it is
# no more destructive than -reinit already is.
#
# Needs vmsync ON THE TARGET HOST (TARGET_VMSYNC_BIN in bench.conf): -promote
# refuses a remote libvirt URI by design, so that a failover works when the
# other site is unreachable and needs no credentials to reach it. Without
# that setting the stage skips rather than failing.

# vmsync_on_host HOST IS_LOCAL BIN SCENARIO PHASE ARGS... -- runs vmsync on a
# specific host and records a results row, for the modes that refuse a remote
# URI and must therefore run where the domain lives.
#
# Not run_vmsync: that one always supplies -source-uri/-target-uri/-source-
# domain/-target-domain plus a prometheus textfile, which is right for a sync
# and wrong for every mode here -- -promote takes only a target, and would
# reject the source flags outright.
vmsync_on_host() {
	local host="$1" is_local="$2" bin="$3" scenario="$4" phase="$5"
	shift 5
	local log_file="$RUN_DIR/logs/${scenario}.${phase}.log"
	RUN_LOG="$log_file"

	# The helper path goes to these runs too, for the same reason it goes to
	# every other one: the harness must not leave it to vmsync's own default,
	# which is a different path from the one the preflight checked. None of the
	# modes reached through here moves data today -- -promote, -update-role and
	# the fence reads need no bridge -- so this changes nothing about what they
	# do; it means the next mode that does use the helper cannot silently pick
	# up a different binary than the one this harness verified.
	set -- -bridge-helper-path "$(bridge_helper_path)" "$@"

	log "-> $scenario/$phase (on $host)"
	log "   $bin $*"
	if [ "$DRY_RUN" = yes ]; then
		RUN_RC=0
		RUN_OUT=""
		results_row "$CSV" "$scenario" "$phase" DRYRUN 0 "" "" "" "" "dry run -- not executed"
		return 0
	fi

	set +e
	RUN_OUT="$(maybe_ssh_cmd "$is_local" "$host" "$bin" "$@" 2>&1)"
	RUN_RC=$?
	set -e
	printf '%s\n' "$RUN_OUT" >"$log_file"
	log "   exit=$RUN_RC"
	return 0
}

# vmsync_meta_field URI DOMAIN FIELD -> the value of one vmsync metadata
# field, or empty when absent.
#
# The value lives in an `id` ATTRIBUTE, not in element text -- see
# libvirtsync.buildMetadataEntry, which writes <vmsync:role id="promoted"/>.
# Matching on local-name() sidesteps whatever namespace prefix virsh chooses
# to echo back.
vmsync_meta_field() {
	local uri="$1" domain="$2" field="$3"
	virsh_uri "$uri" metadata "$domain" --uri "$VMSYNC_METADATA_URI" --config 2>/dev/null \
		| xmllint --xpath "string(//*[local-name()='${field}']/@id)" - 2>/dev/null || true
}

# meta_field_until URI DOMAIN FIELD WANT LIMIT -- poll one vmsync metadata field
# until it reads WANT, for up to LIMIT seconds. Prints the last value read, and
# returns 0 the moment it matches, 1 if it never did, 2 if it was asked for
# something it cannot answer.
#
# FOR A FIELD WRITTEN BY SOMETHING THIS HARNESS IS NOT WAITING ON. A metadata
# field is written at some point inside another process's run, and observing
# that run's SIDE EFFECTS -- a domain going shut off, a replica appearing --
# says nothing about whether it has reached the write yet. Sampling once at
# that moment reads the field as it was before, which for a field nothing has
# ever written is empty, and reports a working engine as a broken one.
#
# Read, then stop if the answer is in, then stop if the budget is out: so
# LIMIT=0 is one read rather than none -- a caller who will not wait still
# wants the answer -- and a run that is out of budget does not sleep one more
# time on its way to saying so.
#
# Not for a field that must NOT change. Polling for an absence would pass on
# the first read, which is the same bug in the other direction -- compare
# before against after instead, the way stage 25 does with last_checkpoint.
# That restriction is enforced below rather than only written here.
#
# An empty value read from a reachable host and one read from a host that could
# not be reached are the same empty string: vmsync_meta_field discards every
# error it meets. So a wait that ends empty is not evidence that nothing was
# written, and the caller's message has to say so.
meta_field_until() {
	local uri="$1" domain="$2" field="$3" want="$4" limit="$5" waited=0 got=""
	# An empty WANT is a caller's mistake, not an operator's: the first read
	# satisfies it, including a read that failed, so a check resting on it
	# would pass for ever and nothing would ever say why.
	if [ -z "$want" ]; then
		warn "meta_field_until was asked to wait for an empty value of '$field' on $domain: the first read satisfies that, including a read that failed. Compare before against after instead."
		return 2
	fi
	# A LIMIT that is not a whole number IS an operator's -- "90s", "1m" --
	# and it is the one input that must not be left to the loop. `[ 0 -ge 90s ]`
	# exits 2 on every pass and an `if` reads that as "the budget is not spent",
	# so the wait would never end and the run would never reach its report. One
	# read and a warning instead: every other wait in this file degrades to no
	# wait at all on the same typo, and does it silently.
	case $limit in
	'' | *[!0-9]*)
		warn "meta_field_until: the wait for '$field' on $domain must be a whole number of seconds, not '$limit' -- not waiting at all. Fix the setting in $CONF."
		limit=0
		;;
	esac
	while :; do
		got="$(vmsync_meta_field "$uri" "$domain" "$field")"
		if [ "$got" = "$want" ]; then break; fi
		if [ "$waited" -ge "$limit" ]; then break; fi
		sleep 2
		waited=$((waited + 2))
	done
	printf '%s' "$got"
	[ "$got" = "$want" ]
}

# vmsync_meta_set_field URI DOMAIN FIELD VALUE -- add or replace ONE field in a
# domain's vmsync metadata, leaving every other field as it was. Prints the
# element as it was BEFORE the change, for vmsync_meta_restore. Returns 1 and
# changes nothing if it is not sure what it is looking at.
#
# Read-splice-write, because `virsh metadata --set` replaces the whole element:
# setting one field the obvious way would take replication_role,
# last_checkpoint and the promotion record with it. The engine then REFUSES to
# merge into metadata it cannot parse (metadataFieldsFromFragment), so a
# malformed write does not degrade -- it wedges the pair until somebody removes
# the element by hand. Hence the shape check before splicing and the xmllint
# check after: on anything unexpected this declines rather than guessing.
#
# Only for fixtures that need a marker the engine would otherwise only write
# by failing. Nothing here should use it to fake a result.
vmsync_meta_set_field() {
	local uri="$1" domain="$2" field="$3" value="$4" cur spliced
	cur="$(virsh_uri "$uri" metadata "$domain" --uri "$VMSYNC_METADATA_URI" --config 2>/dev/null)" || cur=""
	# Must look like vmsync's own element, opening and closing. An empty read
	# is also a decline: an element built from nothing would be the only thing
	# on the domain and would drop whatever failed to be read.
	case "$cur" in
		*"<vmsync"*"</vmsync>"*) ;;
		*) return 1 ;;
	esac
	# Any existing copy of the field goes first, so this is idempotent.
	spliced="$(printf '%s\n' "$cur" \
		| sed "s|<${field}[^>]*/>||g" \
		| sed "s|</vmsync>|<${field} id=\"${value}\"/></vmsync>|")"
	printf '%s\n' "$spliced" | xmllint --noout - 2>/dev/null || return 1
	virsh_uri "$uri" metadata "$domain" --uri "$VMSYNC_METADATA_URI" \
		--key vmsync --set "$spliced" --config >/dev/null 2>&1 || return 1
	printf '%s\n' "$cur"
}

# vmsync_meta_restore URI DOMAIN ELEMENT -- put an element back verbatim.
#
# Verbatim, rather than splicing the fixture field back out: undoing an edit
# with a second edit doubles the chance of leaving something malformed, and the
# original string is already in hand.
vmsync_meta_restore() {
	local uri="$1" domain="$2" xml="$3"
	[ -n "$xml" ] || return 0
	virsh_uri "$uri" metadata "$domain" --uri "$VMSYNC_METADATA_URI" \
		--key vmsync --set "$xml" --config >/dev/null 2>&1 \
		|| warn "could not restore $domain's vmsync metadata after a fixture; check it with: virsh -c '$uri' metadata '$domain' --uri '$VMSYNC_METADATA_URI' --config"
}

# replica_incomplete URI DOMAIN -> the raw replica_incomplete value, or empty.
#
# vmsync writes this on the TARGET before a full copy starts destroying the
# replica that is there, and clears it in the same write that records the copy
# as finished. Its PRESENCE is the finding, which is why every caller here
# tests for emptiness rather than for a shape -- an unreadable value still
# refuses a promotion, and a harness that only recognised well-formed ones
# would report a pass for a build that had stopped refusing.
#
# --config, like everything vmsync_meta_field reads: that is the persistent
# definition, which is what -promote reads (DOMAIN_XML_INACTIVE) and the only
# copy that outlives the process that wrote it.
replica_incomplete() {
	vmsync_meta_field "$1" "$2" replica_incomplete
}

# replica_incomplete_key VALUE KEY -> one key's value out of that line.
#
# The value is a single line of comma-separated k=v pairs
# (verb, at, action, host, aside) and this matches the key EXACTLY rather than
# by substring: an assertion about `at` that silently read `verb` instead, or
# one about `aside` that matched some later key ending in those letters, would
# be a passing check on the wrong field.
replica_incomplete_key() {
	printf '%s' "$1" | awk -v k="$2" -F, '{
		for (i = 1; i <= NF; i++) {
			n = index($i, "=")
			if (n > 0 && substr($i, 1, n - 1) == k) { print substr($i, n + 1); exit }
		}
	}'
}

# replica_incomplete_key_count VALUE KEY -> how many times KEY appears.
#
# Exists for one assertion: the field is single-valued and NEVER appended to,
# so a second `aside=` would name a second displaced set that does not exist
# and leave the refusal unable to say what to put back. Counting is the only
# way to notice, since replica_incomplete_key stops at the first match.
replica_incomplete_key_count() {
	printf '%s' "$1" | awk -v k="$2" -F, '{
		c = 0
		for (i = 1; i <= NF; i++) {
			n = index($i, "=")
			if (n > 0 && substr($i, 1, n - 1) == k) c++
		}
		print c
	}'
}

# fo_check SCENARIO LABEL OK DETAIL -- records one assertion, where OK is 0
# for pass and anything else for fail.
#
# Call sites compute OK with an explicit `if [ ... ]; then fo_ok=0; else
# fo_ok=1; fi` rather than testing and reading $? on the next line. That
# looks more verbose than it needs to be and is not: this script runs under
# `set -e`, where a bare failing `[ ... ]` is a failing command and aborts
# the whole harness -- so the obvious spelling would turn the first failed
# assertion into a silent exit instead of a recorded FAIL, which is the
# opposite of what a test stage is for.
fo_check() {
	local scenario="$1" label="$2" ok="$3" detail="${4:-}"
	if [ "$DRY_RUN" = yes ]; then
		# Nothing ran, so nothing was proven. Recording a PASS here would
		# make --dry-run report a clean failover test against hosts that
		# were never contacted, which is worse than reporting nothing.
		log "   SKIP (dry run): $label"
		results_row "$CSV" "$scenario" "${label// /_}" DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi
	if [ "$ok" = 0 ]; then
		log "   PASS: $label"
		results_row "$CSV" "$scenario" "${label// /_}" 0 "" "" "" "" "" "PASS"
	else
		warn "FAIL: $label${detail:+ -- $detail}"
		# results_row strips commas itself -- including from the label, where
		# one left in place makes a failing check disappear from the stage
		# verdict entirely. Nothing to remember here.
		results_row "$CSV" "$scenario" "${label// /_}" 1 "" "" "" "" "" "FAIL $detail"
		FAILOVER_FAILURES=$((FAILOVER_FAILURES + 1))
	fi
}

# ungraded_row records a check that did NOT run, so the stage verdict can
# still account for it. The sibling of fo_check, and it takes the same label so
# the row lands in the same phase column: that is what lets two runs be diffed
# on a named check rather than on a count.
#
# KIND is one of two words and the difference is not decoration:
#   N/A  -- the check does not apply to this configuration. Nothing is missing.
#   SKIP -- it applies and could not be attempted. Somebody may want to chase it.
# A SKIP whose stated cause did not happen is worse than no row at all, because
# somebody reads it -- which is why the two are separate rather than one word
# covering both.
#
# WHY THIS EXISTS. stage_verdict is computed by awk over the results CSV, so a
# check that returns without leaving a row is indistinguishable from one that
# was never in the suite: the denominator simply moves. The verify stage read
# "14 checks passed" where fifteen were intended, the fifteenth present only as
# a log line no tooling reads, and no amount of diffing two runs could show
# that a check had stopped running. Returning quietly is the one thing a check
# must not do.
ungraded_row() {
	local scenario="$1" label="$2" kind="$3" reason="${4:-}"
	log "   ${kind}: ${label}${reason:+ -- $reason}"
	results_row "$CSV" "$scenario" "${label// /_}" "" "" "" "" "" "" "$kind $reason"
}

FAILOVER_FAILURES=0

# clear_target_promotion -> puts the target back to role=target. Prints
# nothing on success; returns non-zero if it did not take.
#
# Used by the cleanup path, where going through vmsync is the point: this is
# the same -update-role an operator would run, and a stage that quietly
# reset state some other way would hide that it had stopped working. The
# PRE-condition reset deliberately does not use it -- see reset_pair_state.
clear_target_promotion() {
	# Three commands, in this order, because -update-role=target is now gated
	# on the durable promotion record and a promotion writes one.
	#
	# paused first: the release refuses a domain still marked promoted, since a
	# demotion re-records the trace and releasing before demoting would be a
	# silent no-op. Then the release, then the retarget. Failures of the first
	# two are deliberately NOT fatal here -- this runs on the cleanup path
	# against a target that may be in any state, including one that was never
	# promoted at all (where both are no-ops, and the release exits 0 saying
	# there was nothing to release). What decides the outcome is the role read
	# at the end, which is the only thing later stages care about.
	ssh_host_cmd "$TARGET_HOST" "$TARGET_VMSYNC_BIN" \
		-update-role paused -target-uri qemu:///system -target-domain "$TARGET_DOMAIN" \
		>/dev/null 2>&1 || true
	ssh_host_cmd "$TARGET_HOST" "$TARGET_VMSYNC_BIN" \
		-release-promotion -target-uri qemu:///system -target-domain "$TARGET_DOMAIN" \
		>/dev/null 2>&1 || true
	ssh_host_cmd "$TARGET_HOST" "$TARGET_VMSYNC_BIN" \
		-update-role target -target-uri qemu:///system -target-domain "$TARGET_DOMAIN" \
		>/dev/null 2>&1 || return 1
	[ "$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)" = target ]
}

# retarget_promoted_target SC LABEL LOCAL_URI -- put a PROMOTED target back to
# role=target, through vmsync, with each command logged like any other run.
#
# Three commands, and the order is forced: a promotion writes a durable
# last_promoted_at, -update-role=target is refused while it stands, and
# -release-promotion refuses a domain still marked promoted (a demotion
# re-records the trace, so releasing first would silently do nothing).
#
# Its own helper rather than three lines repeated at each site, because the
# sites are all cleanup paths in stages whose real subject is something else --
# a verify failure, an interrupted rebuild -- and a stage that fails to put the
# role back does not merely fail its own sub-test. Every later sync into the
# target is refused, and several of these stages heal their replica with a sync
# from a RETURN trap, so leaving the role wrong turns one cleanup slip into a
# die() with a knowingly corrupted replica still in place.
#
# Sets RUN_RC from the last command, so a caller can check the outcome the same
# way it would check a single run.
retarget_promoted_target() {
	local sc="$1" label="$2" local_uri="$3"
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" "${label}-demote" \
		-update-role paused -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN"
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" "${label}-release" \
		-release-promotion -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN"
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" "$label" \
		-update-role target -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN"
}

# has_vmsync_metadata URI DOMAIN -> true when the domain carries a vmsync
# metadata block at all.
has_vmsync_metadata() {
	virsh_uri "$1" metadata "$2" --uri "$VMSYNC_METADATA_URI" --config >/dev/null 2>&1
}

# reset_pair_state STAGE -- wipes vmsync's own metadata off the domains this
# stage is about to use, so it starts from a known state.
#
# Deliberately virsh rather than `vmsync -update-role`, and that is the whole
# point of doing it here. A harness that resets state through the code it is
# testing cannot recover when that code is broken: when writing metadata
# failed outright, -update-role failed with it, every run left the target
# promoted, and the next run then failed at its baseline for reasons that
# said nothing about the real fault. virsh talks to libvirt directly and has
# no such dependency.
#
# Wiping the whole block rather than just the role is safe here and slightly
# better: these stages -reinit the target immediately, so nothing in it is
# worth keeping, it sweeps up any junk an interrupted run or a hand-run
# probe left behind, and it makes the stage's own "the sync recorded a
# replica_source" assertion prove the sync wrote it rather than that it
# happened to be there already.
#
# The source is only touched by Stage 7, which sets it paused when it fences;
# its replica_targets and last_replicated_* are rewritten by that stage's own
# baseline sync before anything reads them.
reset_pair_state() {
	local stage="$1" also_source="${2:-no}"
	[ "$DRY_RUN" = yes ] && return 0

	if has_vmsync_metadata "$TARGET_URI" "$TARGET_DOMAIN"; then
		log "   resetting $TARGET_DOMAIN's vmsync metadata on $TARGET_HOST before starting"
		virsh_uri "$TARGET_URI" metadata "$TARGET_DOMAIN" --uri "$VMSYNC_METADATA_URI" --remove --config >/dev/null 2>&1 \
			|| warn "could not clear the target's vmsync metadata; if it is still marked promoted every sync below will be refused"
	fi

	if [ "$also_source" = yes ] && has_vmsync_metadata "$SOURCE_URI" "$SOURCE_DOMAIN"; then
		log "   resetting $SOURCE_DOMAIN's vmsync metadata on $SOURCE_HOST before starting"
		virsh_uri "$SOURCE_URI" metadata "$SOURCE_DOMAIN" --uri "$VMSYNC_METADATA_URI" --remove --config >/dev/null 2>&1 \
			|| warn "could not clear the source's vmsync metadata; a leftover paused role from an interrupted run may still be there"
	fi
	return 0
}

# warn_target_still_promoted [ROLE] says what has to be done by hand, in full.
#
# Worth being explicit rather than terse: a target left with a role that
# refuses syncs refuses EVERY later one, including the next stage's baseline
# and every scheduled run in the estate, and the symptom is a sync failing for
# reasons that say nothing about the role.
#
# ROLE defaults to promoted, which is what all but one caller means. Stage 10
# passes paused: the cure is the same command, but telling an operator their
# target is "marked promoted" when it is not sends them looking for a failover
# that never happened.
warn_target_still_promoted() {
	warn "$TARGET_DOMAIN on $TARGET_HOST is still marked ${1:-promoted}. Every sync into it -- this harness's later stages included -- will be refused until that is cleared. Run these on $TARGET_HOST, in this order:  ${TARGET_VMSYNC_BIN:-vmsync} -update-role paused -target-uri qemu:///system -target-domain $TARGET_DOMAIN  &&  ${TARGET_VMSYNC_BIN:-vmsync} -release-promotion -target-uri qemu:///system -target-domain $TARGET_DOMAIN  &&  ${TARGET_VMSYNC_BIN:-vmsync} -update-role target -target-uri qemu:///system -target-domain $TARGET_DOMAIN"
	warn "the middle command is why there are three: a copy that has been promoted keeps a durable last_promoted_at, and -update-role=target is refused while it stands. The demotion first, because the release refuses a domain still marked promoted."
	warn "if $TARGET_DOMAIN is also RUNNING, stop it before any of the three: vmsync refuses to record a running promoted domain as anything but source, and -release-promotion refuses a running domain outright. No bench stage starts a promoted target, so this should not happen -- if it has, something started it."
}

# require_target_syncable -- confirms the reset actually took.
#
# reset_pair_state removes the metadata; this checks the result, because a
# target still carrying `promoted` or `source` refuses every sync below and
# the failure would otherwise surface three minutes into a full copy, as a
# role error that says nothing about the stage that left it there.
require_target_syncable() {
	local stage="$1" role
	[ "$DRY_RUN" = yes ] && return 0
	role="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"
	case "$role" in
	# paused is here because Stage 10 can create it: a restore deliberately
	# pauses the replica it rolled back. It heals on the way out, but a run
	# interrupted mid-stage leaves it set, and a sync into a paused target is
	# refused exactly as one into a promoted target is.
	promoted | source | paused)
		warn "$stage: the target's replication_role is still '$role' after resetting it, so every sync into it would be refused -- skipping."
		warn_target_still_promoted "$role"
		results_row "$CSV" "$stage" skipped 0 "" "" "" "" "" "SKIPPED target role is $role"
		return 1
		;;
	esac

	# The role is not the only thing that refuses a sync any more. A copy that
	# has been promoted keeps last_promoted_at through every role change, and
	# the sync gate reads it -- so a leftover trace from an interrupted stage
	# refuses the baseline below with a message about production data, three
	# minutes into a full copy, on a domain whose role reads perfectly fine.
	#
	# reset_pair_state removes the whole metadata block so this should never
	# fire; it is here because "should never" is exactly the class of thing that
	# cost a debugging session the last time a new field was added to the
	# refusals and not to this check.
	local served
	served="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_promoted_at)"
	if [ -n "$served" ]; then
		warn "$stage: the target still carries last_promoted_at='$served' after resetting it, so every sync into it would be refused as an overwrite of data that served live -- skipping."
		warn "clear it on $TARGET_HOST with:  ${TARGET_VMSYNC_BIN:-vmsync} -release-promotion -target-uri qemu:///system -target-domain $TARGET_DOMAIN"
		results_row "$CSV" "$stage" skipped 0 "" "" "" "" "" "SKIPPED target carries last_promoted_at"
		return 1
	fi
	return 0
}

# target_disk_owner -> "user:group" of the target domain's disk, or empty.
target_disk_owner() {
	local path
	path="$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$TAMPER_DISK_DEV")" || true
	[ -n "$path" ] || return 0
	ssh_host_cmd "$TARGET_HOST" stat -c %U:%G "$path" 2>/dev/null | tr -d '[:space:]' || true
}

# disks_unreachable_by_qemu QEMU_USER -> the target disks that account cannot
# READ, one per line. Empty output means every disk is reachable.
#
# The only assertion in this harness that does not run as root, and that is the
# whole reason it exists. Every other target-side check goes through
# ssh_host_cmd as $SSH_USER -- root -- which traverses a 0700 directory owned
# by somebody else and reads a disk qemu cannot touch. So a replica whose
# PARENT DIRECTORY is unreachable looks perfect to `stat -c %U:%G`, and then
# refuses to boot with an error naming the disk file, whose own ownership is
# correct. Checking the disks and not the path to them is how that went
# unnoticed: vmsync owns only the directories it creates itself, by design, so
# a pre-existing one can be root-owned and 0700 with every disk inside it
# correctly owned.
#
# `test -r` as the qemu account asks the question libvirt actually asks. It
# fails on an unreadable file AND on any directory above it the account cannot
# search, which is the second case and the one nothing else here can see.
#
# Every disk, not just $TAMPER_DISK_DEV: the ownership checks above resolve one
# device, and a multi-disk domain can have one disk right and another wrong.
#
# runuser first because the qemu account's shell is normally nologin, which
# defeats a bare `su`; `su -s /bin/sh` is the fallback for a host without
# util-linux's runuser.
disks_unreachable_by_qemu() {
	local u="${1:-}" path
	[ -n "$u" ] || return 0
	while IFS= read -r path; do
		[ -n "$path" ] || continue
		ssh_host_cmd "$TARGET_HOST" \
			"runuser -u '$u' -- test -r '$path' || su -s /bin/sh -c \"test -r '$path'\" '$u'" \
			>/dev/null 2>&1 || printf '%s\n' "$path"
	done < <(target_disk_paths)
	return 0
}

# expected_qemu_owner -> the "user:group" the target host's libvirt would run
# qemu as, by the same rule vmsync itself uses.
#
# Reimplemented here rather than read out of vmsync's log on purpose: a test
# that asked the thing under test what the right answer was would pass just as
# happily when both were wrong together.
expected_qemu_owner() {
	local u g
	for u in qemu libvirt-qemu; do
		if ssh_host_cmd "$TARGET_HOST" getent passwd "$u" >/dev/null 2>&1; then
			g=qemu
			[ "$u" = libvirt-qemu ] && g=kvm
			if ssh_host_cmd "$TARGET_HOST" getent group "$g" >/dev/null 2>&1; then
				printf '%s:%s' "$u" "$g"
			else
				printf '%s:' "$u"
			fi
			return 0
		fi
	done
	return 0
}

# stage_failover_disk_owner asserts the three ways a target disk can end up
# with the right owner, each of which only happens when a file is CREATED --
# hence a full sync per property.
# owner_checks_ungraded records the three ownership checks below as not run.
#
# One list, because stage_failover_disk_owner abandons them from three
# different points and three copies of the same labels would drift apart --
# and a label that drifts lands in a different phase column, which is exactly
# the diffability these rows exist to provide.
owner_checks_ungraded() {
	local kind="$1" reason="$2" label
	for label in \
		"-reinit preserves the ownership it replaces" \
		"an explicit -target-disk-owner overrides the preserved one" \
		"every replica disk is readable by the qemu account"; do
		ungraded_row "$sc" "$label" "$kind" "$reason"
	done
}

stage_failover_disk_owner() {
	local sc="$1"
	if [ "$DRY_RUN" = yes ]; then
		# Every check here reads real state back off the target host, so
		# there is nothing meaningful to print for a dry run -- but saying so
		# beats a preview that silently omits two full syncs.
		log "   (dry run: the disk-ownership checks read live state and run two extra -reinit syncs, so they do nothing here)"
		# Recorded, because fo_check records its own dry runs and a stage that
		# silently contributes nothing on --dry-run is the one shape that
		# cannot be told from a stage whose checks were removed.
		owner_checks_ungraded "SKIP" "dry run -- these checks read live state and run two extra -reinit syncs"
		return 0
	fi

	local expected expected_user expected_group
	expected="$(expected_qemu_owner)"
	expected_user="${expected%%:*}"
	expected_group="${expected#*:}"

	if [ -z "$expected_user" ]; then
		warn "the target host has no qemu or libvirt-qemu account, so there is no way to say what SHOULD own its disks -- skipping the ownership checks"
		results_row "$CSV" "$sc" disk_ownership 0 "" "" "" "" "" "SKIP no known qemu account on the target"
		return 0
	fi
	log "   target host runs qemu as '$expected_user' -- checking disk ownership against that"

	# 1. A first-ever sync. The baseline above created these files from
	#    scratch, which is the case that was broken: nothing preserved,
	#    nothing configured, and every distribution ships qemu.conf with the
	#    setting commented out.
	local owner user
	owner="$(target_disk_owner)"
	user="${owner%%:*}"
	if [ "$user" = "$expected_user" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "a fresh sync leaves the disk owned by the qemu user" "$fo_ok" \
		"disk is '$owner' want user '$expected_user'"

	# Stated separately because root is the specific signature of the bug,
	# and a failure saying so is more use than one saying "not qemu".
	if [ "$user" != root ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the disk is not left owned by the SSH user vmsync ran as" "$fo_ok" \
		"disk is '$owner' -- a root-owned disk is one the promoted domain cannot open"

	if [ -z "$expected_group" ]; then
		owner_checks_ungraded "N/A" "no group was available to use as an ownership sentinel"
		return 0
	fi

	# 2. -reinit must PRESERVE ownership. This is the sharper half of the
	#    bug: reinit renames the correctly-owned disk aside and creates a
	#    fresh root-owned one, silently turning a bootable replica into one
	#    qemu cannot open.
	#
	#    The sentinel is the GROUP, set to root while leaving the user alone.
	#    That is deliberately harmless -- the disk stays openable by its
	#    owning user throughout, so an interrupted run never leaves an
	#    unbootable replica behind -- while still being distinguishable from
	#    what detection alone would produce.
	local path
	path="$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$TAMPER_DISK_DEV")" || true
	if [ -z "$path" ]; then
		warn "could not resolve the target disk path -- the reinit ownership checks cannot be attempted"
		owner_checks_ungraded "SKIP" "the target disk path could not be resolved"
		return 0
	fi
	if ! ssh_host_cmd "$TARGET_HOST" chown "${expected_user}:root" "$path"; then
		warn "could not set the sentinel ownership -- the reinit ownership checks cannot be attempted"
		owner_checks_ungraded "SKIP" "the sentinel ownership could not be set"
		return 0
	fi

	bench_sync "$sc" owner-preserve -reinit
	owner="$(target_disk_owner)"
	if [ "$owner" = "${expected_user}:root" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "-reinit preserves the ownership it replaces" "$fo_ok" \
		"disk is '$owner' want '${expected_user}:root' -- a reinit that resets ownership silently breaks a working replica"

	# 3. An explicit -target-disk-owner overrides what was preserved. Runs
	#    last so it also puts the ownership back where it belongs, whatever
	#    the checks above found.
	bench_sync "$sc" owner-explicit -reinit -target-disk-owner "$expected"
	owner="$(target_disk_owner)"
	if [ "$owner" = "$expected" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "an explicit -target-disk-owner overrides the preserved one" "$fo_ok" \
		"disk is '$owner' want '$expected'"

	# Whatever happened above, do not leave the sentinel behind.
	if [ "$owner" != "$expected" ]; then
		warn "restoring the target disk's ownership to $expected by hand after a failed check"
		ssh_host_cmd "$TARGET_HOST" chown "$expected" "$path" \
			|| warn "could not restore ownership on $path -- fix it before promoting this replica"
	fi

	# 4. The question all three checks above leave unanswered: can qemu
	#    actually OPEN these disks? They stat one disk as root, which cannot
	#    see a parent directory the qemu account may not traverse -- and until
	#    this check existed, the only thing in the whole harness that noticed
	#    was stage 7's `-promote -start`, the single place in ~9900 lines that
	#    boots a promoted replica. A replica reported as synced that cannot be
	#    opened is the failure this stage is for, so it is asserted here, on
	#    every disk, as the account that has to do the opening.
	#
	#    Last, deliberately: ownership has just been put back to $expected, so
	#    anything this still finds is about the PATH to the disks rather than
	#    the disks themselves.
	local unreachable
	unreachable="$(disks_unreachable_by_qemu "$expected_user" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
	if [ -n "$unreachable" ]; then fo_ok=1; else fo_ok=0; fi
	fo_check "$sc" "every replica disk is readable by the qemu account" "$fo_ok" \
		"$expected_user cannot read: $unreachable -- check the owner AND MODE of the directories above them, not only the disks. vmsync owns just the directories it creates itself, so a pre-existing 0700 root-owned parent leaves correctly-owned disks unopenable and the replica unbootable"
	return 0
}

stage_failover() {
	log "=== Stage 6: failover -- promotion, fencing, and the way back ==="

	if [ -z "${TARGET_VMSYNC_BIN:-}" ]; then
		warn "TARGET_VMSYNC_BIN is not set in $CONF -- skipping stage 6. -promote must run ON the target host (it refuses a remote libvirt URI by design), so this stage needs to know where vmsync lives there."
		results_row "$CSV" failover skipped 0 "" "" "" "" "" "SKIPPED TARGET_VMSYNC_BIN unset"
		return 0
	fi

	local sc=failover
	# -promote and -update-role act on the host they run on, so the target
	# host is addressed with its own LOCAL uri, never TARGET_URI.
	local src_ref local_uri="qemu:///system"

	if [ "$DRY_RUN" != yes ]; then
		stage_needs_target_shutoff "$CSV" "$sc" "stage failover" || return 0
		reset_pair_state "$sc"
		require_target_syncable "$sc" || return 0
	fi

	# The backstop for everything below. This stage promotes the target and
	# is responsible for putting it back; a die, a Ctrl+C or a failed way
	# back would otherwise leave it promoted, and a promoted target refuses
	# every sync in the estate -- not just this harness's later stages.
	#
	# An EXIT trap rather than RETURN for the same reason Stage 7 uses one:
	# RETURN does not fire on die or on a signal, and those are precisely the
	# cases that would leave it behind.
	FAILOVER_PROMOTED=no
	FAILOVER_CLEANED=no
	failover_cleanup() {
		[ "$FAILOVER_CLEANED" = yes ] && return 0
		FAILOVER_CLEANED=yes
		[ "$FAILOVER_PROMOTED" = yes ] || return 0
		if clear_target_promotion; then
			log "stage 6: the target is back to role=target"
		else
			warn_target_still_promoted
		fi
	}
	trap 'failover_cleanup' EXIT

	# --- baseline: a real replica to promote --------------------------------
	bench_sync "$sc" baseline -reinit
	if [ "$RUN_RC" != 0 ] && [ "$DRY_RUN" != yes ]; then
		warn "baseline full sync failed (see $RUN_LOG) -- aborting stage 6 before anything is promoted$(bench_sync_hint)"
		# Recorded on the way out: a stage that returns non-zero without a
		# row leaves its report section with nothing to show while the
		# summary table above it says FAIL.
		results_row "$CSV" "$sc" stood-down 1 "" "" "" "" "" "FAIL the baseline full sync failed"
		return 1
	fi

	# replica_source is what a bare -fence-source resolves the fence against,
	# so read it once and assert every later reference against THIS rather
	# than against a hostname reconstructed here. It also catches a real
	# regression directly: this field was once written as "127.0.0.1:<vm>",
	# which names every machine and therefore none.
	if [ "$DRY_RUN" != yes ]; then
		src_ref="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replica_source)"
		if [ -n "$src_ref" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the sync recorded a replica_source on the target" "$fo_ok" "got '$src_ref'"
		case "$src_ref" in
		127.0.0.1:* | localhost:*)
			fo_check "$sc" "replica_source names a real host rather than loopback" 1 "got '$src_ref'"
			;;
		*)
			fo_check "$sc" "replica_source names a real host rather than loopback" 0
			;;
		esac

		# The first half of the interrupted-rebuild false-positive guard. The
		# baseline above was a -reinit: it renamed the replica aside, wrote new
		# bases and armed replica_incomplete before it started, so a field
		# still standing here means the clear did not happen -- and everything
		# below would then be testing a promotion of a replica vmsync believes
		# is half-written, which is stage 16's subject and not this one's.
		local incomplete
		incomplete="$(replica_incomplete "$TARGET_URI" "$TARGET_DOMAIN")"
		if [ -z "$incomplete" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "a healthy replica carries no replica_incomplete" "$fo_ok" \
			"the freshly synced target still says replica_incomplete='$incomplete'"
	fi

	# --- disk ownership -----------------------------------------------------
	# The check that would have caught the bug this stage's neighbours were
	# written after: vmsync creates the target's disks by running qemu-img
	# over SSH, so they belong to that SSH user -- root. qemu does not run as
	# root, so a root-owned disk is one the PROMOTED domain cannot open, and
	# that is discovered during a failover on the copy meant to take over.
	#
	# Costs two extra full copies, because each property under test only
	# happens when a disk file is created from scratch.
	stage_failover_disk_owner "$sc"

	# --- promote, WITHOUT arming a fence ------------------------------------
	# The drill case, and the single most important safety property in the
	# fencing design: a promotion that was not asked to arm a fence must
	# authorise nothing at all.
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" promote \
		-promote -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN" \
		-promote-mode planned -promoted-by bench-harness
	if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "promote succeeds against a freshly synced replica" "$fo_ok" "exit $RUN_RC see $RUN_LOG"
	if [ "$fo_ok" = 0 ]; then FAILOVER_PROMOTED=yes; fi

	# The other half of the interrupted-rebuild guard, and the one that names
	# the cause. A refusal firing on a healthy replica shows up in the check
	# above only as "promote failed", with the reason buried in a log nobody
	# opens until the failover is already going badly. This refusal is the one
	# most able to fire wrongly, because it rests on a field being ABSENT
	# rather than on a value being right: anything that armed it and did not
	# clear it -- a strip list a new field was never added to, a clear that
	# moved after the write that was supposed to contain it -- turns every
	# promotion in the estate into a -force-promote.
	#
	# Its own variable, not fo_ok, which the early return below still needs.
	local fo_incomplete=0
	if grep -q 'a full copy of this replica was STARTED and never recorded as finished' "$RUN_LOG" 2>/dev/null; then fo_incomplete=1; fi
	fo_check "$sc" "the ordinary promotion is not refused over an interrupted rebuild" "$fo_incomplete" \
		"-promote named an interrupted rebuild on a replica the baseline sync finished moments ago -- see $RUN_LOG"

	# Everything below this point only means anything against a target that
	# is actually promoted. Running those checks anyway turns ONE root cause
	# into a wall of failures -- and worse, some of them PASS vacuously: "a
	# promotion with no -fence-source arms nothing" is trivially true when no
	# promotion happened at all, which reads as reassurance about a property
	# that was never exercised.
	if [ "$fo_ok" != 0 ] && [ "$DRY_RUN" != yes ]; then
		warn "the promotion failed, so every check that depends on a promoted target is skipped rather than reported as a separate failure -- fix that first, the rest of this stage cannot say anything until it works"
		results_row "$CSV" "$sc" promotion_dependent_checks 0 "" "" "" "" "" "SKIP promote failed"
		# Nothing was changed, so there is nothing to put back: the target
		# is still the healthy replica the baseline left behind.
		return 0
	fi

	if [ "$DRY_RUN" != yes ]; then
		local role promoted_at promoted_from fence_src fence_id
		role="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"
		if [ "$role" = promoted ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the target records role=promoted" "$fo_ok" "got '$role'"

		promoted_at="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" promoted_at)"
		if [ -n "$promoted_at" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the promotion is timestamped" "$fo_ok" "promoted_at empty"

		promoted_from="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" promoted_from)"
		if [ "$promoted_from" = "$src_ref" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "promoted_from names the source the replica came from" "$fo_ok" \
			"got '$promoted_from' want '$src_ref'"

		# The durable half, written by the promotion itself and in the same
		# metadata call. Asserted separately from promoted_at because the two
		# have opposite lifetimes and the whole design rests on that: this one
		# is the only field that will still be here after the role changes, so
		# a promotion that failed to write it leaves nothing at all protecting
		# these disks once the copy is shut down.
		local served_live
		served_live="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_promoted_at)"
		if [ -n "$served_live" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the promotion records that this copy has served live" "$fo_ok" \
			"last_promoted_at empty -- nothing will refuse a sync, restore or force-clean over this copy once its role changes"

		if [ "$served_live" = "$promoted_at" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the durable record and the promotion agree on the time" "$fo_ok" \
			"last_promoted_at='$served_live' promoted_at='$promoted_at' -- written from one clock reading in one call, so they cannot disagree"

		fence_src="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" fence_source)"
		if [ -z "$fence_src" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "a promotion with no -fence-source arms NOTHING" "$fo_ok" \
			"fence_source is '$fence_src' -- a DR drill must not authorise stopping production"
	fi

	# --- a promoted target refuses to be synced into ------------------------
	# The backstop under the whole design. Nothing else in this stage matters
	# if a scheduled sync can still overwrite a domain that is serving live.
	bench_sync "$sc" refuse-sync
	if [ "$DRY_RUN" != yes ]; then
		if [ "$RUN_RC" != 0 ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "syncing into a promoted target is refused" "$fo_ok" \
			"vmsync exited 0 -- see $RUN_LOG"
	fi

	# --- read-fence: reachable, promoted, and NOT fenced --------------------
	# -read-fence is the one failover mode that takes a remote URI, so it runs
	# from here rather than on the target.
	vmsync_on_host "$SOURCE_HOST" "$SOURCE_LOCAL" "$VMSYNC_BIN" "$sc" read-fence-unarmed \
		-read-fence -target-uri "$TARGET_URI" -target-domain "$TARGET_DOMAIN"
	if [ "$DRY_RUN" != yes ]; then
		local reachable trole fid
		if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "-read-fence exits 0 against a reachable peer" "$fo_ok" "exit $RUN_RC"

		reachable="$(json_bool "$RUN_OUT" reachable)"
		if [ "$reachable" = true ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "-read-fence reports the peer as reachable" "$fo_ok" "got '$reachable' from: $RUN_OUT"

		trole="$(json_str "$RUN_OUT" target_role)"
		if [ "$trole" = promoted ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "-read-fence reports the peer's role" "$fo_ok" "got '$trole'"

		fid="$(json_str "$RUN_OUT" id)"
		if [ -z "$fid" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "-read-fence reports no fence when none was armed" "$fo_ok" "got fence id '$fid'"
	fi

	# --- arm a fence on the ALREADY-promoted domain -------------------------
	# The recovery path: promote, notice the old source is still serving, then
	# arm. Re-running -promote must arm the fence without rewriting the
	# original promotion record.
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" arm-fence \
		-promote -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN" \
		-fence-source -promoted-by bench-harness
	if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "a fence can be armed on an already-promoted domain" "$fo_ok" "exit $RUN_RC see $RUN_LOG"

	if [ "$DRY_RUN" != yes ]; then
		local fence_src2 fence_id2 promoted_at2
		fence_src2="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" fence_source)"
		if [ "$fence_src2" = "$src_ref" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the fence names the recorded source" "$fo_ok" \
			"got '$fence_src2' want '$src_ref'"

		fence_id2="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" fence_id)"
		if [ -n "$fence_id2" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the fence has an id, which is what makes it single-use" "$fo_ok" "fence_id empty"

		promoted_at2="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" promoted_at)"
		if [ "$promoted_at2" = "$promoted_at" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "arming a fence leaves the original promotion record alone" "$fo_ok" \
			"promoted_at changed from '$promoted_at' to '$promoted_at2'"

		# And the token must be readable from the other side, which is how the
		# displaced source actually learns about it.
		vmsync_on_host "$SOURCE_HOST" "$SOURCE_LOCAL" "$VMSYNC_BIN" "$sc" read-fence-armed \
			-read-fence -target-uri "$TARGET_URI" -target-domain "$TARGET_DOMAIN"
		local rid rsrc
		rid="$(json_str "$RUN_OUT" id)"
		if [ "$rid" = "$fence_id2" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "-read-fence reports the armed fence id" "$fo_ok" "got '$rid' want '$fence_id2'"

		rsrc="$(json_str "$RUN_OUT" source)"
		if [ "$rsrc" = "$src_ref" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "-read-fence reports who the fence names" "$fo_ok" "got '$rsrc' want '$src_ref'"
	fi

	# --- an unreachable peer is NOT an absence of fencing -------------------
	# Load-bearing: a partition is exactly when a promotion is most likely to
	# have happened and least likely to be visible, so "could not ask" must
	# never read as "nothing is armed".
	if [ "$DRY_RUN" != yes ]; then
		vmsync_on_host "$SOURCE_HOST" "$SOURCE_LOCAL" "$VMSYNC_BIN" "$sc" read-fence-unreachable \
			-read-fence -target-uri "qemu+ssh://vmsync-bench-nonexistent.invalid/system" \
			-target-domain "$TARGET_DOMAIN"
		if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "-read-fence exits 0 for an unreachable peer" "$fo_ok" \
			"exit $RUN_RC -- an unreachable peer is an answer, not a broken invocation"

		local unreachable
		unreachable="$(json_bool "$RUN_OUT" reachable)"
		if [ "$unreachable" = false ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "an unreachable peer reports reachable=false" "$fo_ok" \
			"got '$unreachable' -- silence must never read as 'no fence armed'"
	fi

	# --- the local-URI guard ------------------------------------------------
	# -promote and -shutdown-domain must refuse a remote URI, which is what
	# keeps a failover working when the other site is unreachable. Checked
	# from here because it is rejected before anything is touched.
	case "$TARGET_URI" in
	*+ssh://*)
		if [ "$DRY_RUN" != yes ]; then
			vmsync_on_host "$SOURCE_HOST" "$SOURCE_LOCAL" "$VMSYNC_BIN" "$sc" refuse-remote-uri \
				-shutdown-domain -target-uri "$TARGET_URI" -target-domain "$TARGET_DOMAIN"
			if [ "$RUN_RC" != 0 ]; then fo_ok=0; else fo_ok=1; fi
			fo_check "$sc" "-shutdown-domain refuses a remote libvirt URI" "$fo_ok" "exit $RUN_RC"
		fi
		;;
	*)
		log "   (skipping the remote-URI guard: TARGET_URI is not a +ssh one)"
		;;
	esac

	# --- the way back -------------------------------------------------------
	# -update-role=target is the documented remedy for an unwanted promotion,
	# and it must take the promotion record and the fence with it: a domain
	# carrying role=target alongside a live fence_source would be a token
	# authorising a shutdown that nothing justifies.
	#
	# It is now also gated, and the order below is the whole mechanism in
	# sequence: the release is refused before the demotion, the demotion keeps
	# the durable record, -update-role=target is refused while that record
	# stands, the release then clears it, and only then does the way back open.
	# Every step asserts the refusal AND the recovery -- a gate proven only by
	# its refusals is a gate that might be a lockout.

	# 1. The release refuses to run before the demotion. Not pedantry: a
	#    demotion re-records the trace from promoted_at, so releasing first
	#    and demoting second would silently have no effect, and an operator
	#    would conclude the flag does not work.
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" release-before-demote \
		-release-promotion -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN"
	if [ "$RUN_RC" != 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "-release-promotion refuses a domain still marked promoted" "$fo_ok" \
		"exit $RUN_RC -- a demotion re-records the trace, so releasing first would be a no-op that looks like success"

	# 2. Demote to paused, which is exactly what the console's "Shut down
	#    cleanly" does, and the state CI-09 was about. The record must SURVIVE
	#    it -- that survival is the entire point of the field, and it is the
	#    one assertion in this stage that no other check can substitute for.
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" demote-to-paused \
		-update-role paused -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN"
	if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "-update-role=paused succeeds on a promoted copy" "$fo_ok" "exit $RUN_RC see $RUN_LOG"

	if [ "$DRY_RUN" != yes ]; then
		local paused_trace paused_promoted_at
		paused_trace="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_promoted_at)"
		if [ -n "$paused_trace" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "demoting a promoted copy KEEPS the record that it served live" "$fo_ok" \
			"last_promoted_at is empty after -update-role=paused -- every trace of the failover is then gone, and a restore or force-clean over these disks is refused by nothing"

		# And the present-tense record does go, because a domain marked paused
		# beside a promoted_at describes a failover still in force.
		paused_promoted_at="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" promoted_at)"
		if [ -z "$paused_promoted_at" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "demoting still takes the present-tense promotion record" "$fo_ok" \
			"promoted_at is still '$paused_promoted_at'"
	fi

	# 3. The gate itself: the one act that makes this copy syncable again is
	#    refused while the record stands. This is the step every unattended
	#    path is behind -- a scheduled sync and -reinit-after-failures both
	#    need role=target, and neither can reach it on its own.
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" retarget-refused \
		-update-role target -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN"
	if [ "$RUN_RC" != 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "-update-role=target is refused on a copy that has served live" "$fo_ok" \
		"exit $RUN_RC -- without this refusal the next scheduled sync overwrites a copy that held production data, unattended"

	# 4. The release, which is the one override and has to be typed. After it,
	#    the way back must open -- a gate with no key is a lockout, and the
	#    documented alternative (-invert) is not available to an operator who
	#    has decided the data is disposable.
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" release-promotion \
		-release-promotion -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN"
	if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "-release-promotion succeeds on a demoted copy" "$fo_ok" "exit $RUN_RC see $RUN_LOG"

	if [ "$DRY_RUN" != yes ]; then
		local released_trace
		released_trace="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_promoted_at)"
		if [ -z "$released_trace" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the release clears the record" "$fo_ok" \
			"last_promoted_at is still '$released_trace', so the release did nothing and the pair is wedged"
	fi

	# 5. And now the way back works, which is what the whole sequence is for.
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" update-role-back \
		-update-role target -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN"
	if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "-update-role=target succeeds once the promotion is released" "$fo_ok" "exit $RUN_RC see $RUN_LOG"

	if [ "$DRY_RUN" != yes ]; then
		local role_back fence_back promoted_back trace_back
		role_back="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"
		if [ "$role_back" = target ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the target is a target again" "$fo_ok" "got '$role_back'"

		# Both were cleared by the demotion in step 2 above, which is where
		# they are asserted. Re-read here anyway, because these are the two
		# fields whose survival would be worst and the demotion is not the only
		# write between then and now: the release and this -update-role have
		# both touched the metadata since, and a merge that resurrected either
		# would leave a domain marked target carrying a token that authorises
		# shutting its source down.
		fence_back="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" fence_source)"
		if [ -z "$fence_back" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the fence is still gone at the end of the way back" "$fo_ok" \
			"fence_source is '$fence_back' on a domain marked target"

		promoted_back="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" promoted_at)"
		if [ -z "$promoted_back" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the promotion record is still gone at the end of the way back" "$fo_ok" \
			"promoted_at is '$promoted_back' on a domain marked target"

		trace_back="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_promoted_at)"
		if [ -z "$trace_back" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the released record does not come back" "$fo_ok" \
			"last_promoted_at is '$trace_back' again -- a domain marked target carrying it refuses its own syncs for ever"

		# Recording the failure is not enough. A target left promoted refuses
		# every later sync, so a stage that merely noted it and moved on would
		# hand the next stage a baseline failure with nothing pointing back
		# here -- which is exactly what happened when -update-role could not
		# write metadata at all.
		if [ "$role_back" != target ]; then
			warn "the way back did not take, so this stage is leaving the pair unusable rather than as it found it"
			warn_target_still_promoted
		fi
	fi

	# --- and replication actually resumes -----------------------------------
	# The point of the way back. A role that clears but leaves the pair broken
	# would be a worse outcome than not clearing at all.
	bench_sync "$sc" resync
	if [ "$DRY_RUN" != yes ]; then
		if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "replication resumes once the promotion is undone" "$fo_ok" \
			"exit $RUN_RC see $RUN_LOG"
	fi

	if [ "$DRY_RUN" != yes ]; then
		if [ "$FAILOVER_FAILURES" -eq 0 ]; then
			log "=== Stage 6: all failover assertions passed ==="
		else
			warn "=== Stage 6: $FAILOVER_FAILURES failover assertion(s) FAILED -- see the report and logs/ ==="
		fi
	fi

	# Cleaned up above by the way-back step, so this only has to confirm it
	# and stand the trap down -- leaving it armed would fire again at script
	# exit, after the report had already been printed.
	failover_cleanup
	trap - EXIT
	return 0
}

# --- Stage 7: fencing end to end, with real agents ----------------------------

# Stage 6 proves the fence TOKEN is written and readable. This proves it is
# ACTED ON: a real vmsync-agent on the source host reads the token from the
# promoted peer's own libvirt and shuts its copy down.
#
# THIS STOPS THE SOURCE VM. Every other stage in this harness deliberately
# leaves the source's power state alone -- this one cannot, because a fence
# only ever acts on a RUNNING domain, and a fence that never fires proves
# nothing. It restores the source afterwards (role and power state both), but
# a crash mid-stage leaves the source shut off and `paused`.
#
# The agents run in --standalone mode, which needs no control plane, no
# enrolment and no credential. Their schedule entry is deliberately DISABLED:
# no syncs run, and the fence still fires -- which is the design property
# being demonstrated, since a displaced source is very often one whose
# replication was already switched off.
#
# An agent is started on BOTH hosts, and the target's has a real job: it must
# NOT fence the promoted domain. sweepFences skips anything whose role is not
# source, and a bug there would stop the copy that just took over.

# agent_standalone_config VM -> the JSON for a --standalone agent that
# schedules nothing and exists only to run its fence loop.
agent_standalone_config() {
	# "config_version" is REQUIRED in a hand-written schedule: the standalone
	# decoder is strict, so a file without one is refused rather than assumed
	# to be current.
	printf '{\n  "config_version": 1,\n  "report_interval_seconds": 60,\n  "poll_wait_seconds": 30,\n  "schedule": [\n    { "vm": "%s", "interval_seconds": 86400, "enabled": false, "profile": {} }\n  ]\n}\n' "$1"
}

# agent_local_config STATE_DIR VMSYNC_BIN -> the agent's own settings file.
#
# The agent takes no configuration flags any more: everything except which
# file to read now lives in this document. Mode is the ABSENCE of a
# "control_plane" block, which is what makes this a standalone agent -- there
# is no --standalone flag to pass and no way for the two to disagree.
#
# prometheus_dir is set to the same scratch directory, which is what makes the
# agent write metrics at all: the loop that produces them is gated on this being
# non-empty (cmd/vmsync-agent/main.go), so without it a stage cannot assert on
# anything the agent publishes -- and the split-brain and fenced-running gauges
# are the only place some conditions are ever reported.
agent_local_config() {
	printf '{\n  "config_version": 1,\n  "state_dir": "%s",\n  "vmsync_path": "%s",\n  "schedule_file": "%s/schedule.json",\n  "prometheus_dir": "%s",\n  "log": { "debug": true }\n}\n' "$1" "$2" "$1" "$1"
}

# agent_start HOST IS_LOCAL AGENT_BIN VMSYNC_BIN_THERE VM WORKDIR -> prints
# the agent's PID.
#
# VMSYNC_BIN_THERE is passed explicitly rather than read from an outer
# variable: the agent shells out to vmsync on ITS OWN host, so the source and
# target agents need different paths, and relying on bash's dynamic scoping
# to carry that in would be a trap for whoever edits this next.
agent_start() {
	local host="$1" is_local="$2" bin="$3" vmsync_there="$4" vm="$5" dir="$6"
	agent_standalone_config "$vm" | run_shell_on "$host" "$is_local" \
		"mkdir -p '$dir' && cat > '$dir/schedule.json'"
	# The agent's own settings are a second file now, not flags.
	agent_local_config "$dir" "$vmsync_there" | run_shell_on "$host" "$is_local" \
		"cat > '$dir/agent.json'"
	# setsid so the agent survives this ssh session closing, which it
	# otherwise would not: without it the remote shell's exit takes the
	# whole process group with it and the fence sweep never happens.
	run_shell_on "$host" "$is_local" \
		"setsid nohup '$bin' --standalone --config '$dir/agent.json' >'$dir/agent.log' 2>&1 < /dev/null & echo \$!"
}

agent_stop() {
	local host="$1" is_local="$2" pid="$3" dir="$4"
	[ -n "$pid" ] || return 0
	# TERM, not KILL: the agent unwinds its loops on SIGTERM, and a KILL
	# mid-shutdown is exactly the crash whose ledger handling this stage is
	# not trying to test.
	run_shell_on "$host" "$is_local" "kill $pid 2>/dev/null || true" || true
}

stage_fence_agent() {
	log "=== Stage 7: fencing end to end, with real agents ==="

	if [ -z "${TARGET_VMSYNC_BIN:-}" ] || [ -z "${SOURCE_AGENT_BIN:-}" ]; then
		warn "TARGET_VMSYNC_BIN and SOURCE_AGENT_BIN must both be set in $CONF -- skipping stage 7. This stage needs vmsync on the target host (to promote) and vmsync-agent on the source host (to be fenced)."
		results_row "$CSV" fence-agent skipped 0 "" "" "" "" "" "SKIPPED binaries unset"
		return 0
	fi

	local sc=fence-agent
	# Both -promote and -update-role act on the host they run on, so both
	# ends use a LOCAL uri -- that restriction is the whole reason a failover
	# needs no credentials to reach the site it is failing away from.
	local local_uri="qemu:///system"
	local agent_dir="${AGENT_WORK_DIR:-/var/tmp/vmsync-bench-agent}"
	local src_pid="" tgt_pid=""
	# Where the source's agent finds vmsync on its own host. VMSYNC_BIN, because
	# this stage already requires SOURCE_LOCAL=yes -- the harness is running on
	# the source, so its own binary is the source's binary. A SOURCE_VMSYNC_BIN
	# override defaulting to this would be one more path to keep in step and
	# never a different value in any working configuration.
	local src_vmsync="$VMSYNC_BIN"

	if [ "$DRY_RUN" = yes ]; then
		log "   (dry run: stage 7 starts real background agents and stops the source VM, so it does nothing here)"
		results_row "$CSV" "$sc" skipped DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	# Before the power check, so a run that skips below still leaves the pair
	# clean. A killed Stage 7 leaves the source both shut off AND paused, and
	# clearing the role here means the operator only has to start it.
	#
	# The source's role matters more here than it looks: a fence sweep skips
	# any domain whose role is not `source`, so a leftover `paused` would
	# make the fence silently never fire and this stage fail its central
	# assertion for a reason that has nothing to do with fencing.
	reset_pair_state "$sc" yes

	# A fence only ever acts on a RUNNING domain. Skipping rather than
	# starting the source ourselves, the same way Stage 4 does.
	local src_state
	src_state="$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN")" || {
		warn "cannot query the source domain's state${src_state:+: $src_state}"
		# Recorded for the same reason as the baseline abort below.
		results_row "$CSV" "$sc" stood-down 1 "" "" "" "" "" "FAIL could not query the source domain state"
		return 1
	}
	if [ "$src_state" != running ]; then
		warn "source domain '$SOURCE_DOMAIN' is '$src_state', not running -- skipping stage 7. A fence only acts on a running domain, and this harness does not start the source itself."
		results_row "$CSV" "$sc" skipped 0 "" "" "" "" "" "SKIPPED source not running"
		return 0
	fi

	stage_needs_target_shutoff "$CSV" "$sc" "stage fence-agent" || return 0
	require_target_syncable "$sc" || return 0

	# Whatever happens below, put the pair back: kill the agents, clear both
	# roles, start the source again.
	#
	# Registered as an EXIT trap, not a RETURN one, and guarded so it runs at
	# most once. RETURN would not fire on `die` (which exits) or on Ctrl+C --
	# and those are precisely the cases that would otherwise leave the source
	# shut off and `paused`, with every later sync refused and nothing on
	# screen saying why.
	FENCE_AGENT_CLEANED=no
	fence_agent_cleanup() {
		[ "$FENCE_AGENT_CLEANED" = yes ] && return 0
		FENCE_AGENT_CLEANED=yes
		log "stage 7: restoring the pair"
		agent_stop "$SOURCE_HOST" "$SOURCE_LOCAL" "$src_pid" "$agent_dir"
		agent_stop "$TARGET_HOST" no "$tgt_pid" "$agent_dir"

		# This stage PROMOTED the target, and a promotion boots it. Nothing
		# here started it deliberately, so it is easy to forget -- but every
		# stage that syncs into the target refuses to run while it is up, and
		# that refusal is a die(), which ends the whole run without a report.
		# So "restoring the pair" has to mean both halves, not just the source
		# this stage fenced.
		#
		# virsh rather than `vmsync -shutdown-domain`, for the reason
		# reset_pair_state gives: a harness that restores state through the
		# code under test cannot recover when that code is broken. It would
		# also mark replication paused, which the role reset below would then
		# have to undo.
		local tgt_now waited=0
		tgt_now="$(dom_state "$TARGET_URI" "$TARGET_DOMAIN" 2>/dev/null || true)"
		if [ "$tgt_now" = running ]; then
			# This domain was BOOTED by the promotion moments ago, which is
			# exactly the case a single fire-and-forget ACPI request cannot
			# handle -- see graceful_shutdown, which re-sends.
			log "   shutting the promoted target down again (this stage started it by promoting it)"
			if ! graceful_shutdown "$TARGET_URI" "$TARGET_DOMAIN" \
				"$TARGET_SHUTDOWN_WAIT_SECONDS" "the promoted target"; then
				warn "the promoted target did not shut down gracefully within ${SHUTDOWN_WAITED}s despite ${SHUTDOWN_ATTEMPTS} shutdown request(s) -- destroying it. It is a disposable replica and the next stage reinitialises it anyway, but leaving it running would make every later stage refuse to sync. Raise TARGET_SHUTDOWN_WAIT_SECONDS if this guest is legitimately slow to stop."
				virsh_uri "$TARGET_URI" destroy "$TARGET_DOMAIN" >/dev/null 2>&1 || true
			fi
			tgt_now="$(dom_state "$TARGET_URI" "$TARGET_DOMAIN" 2>/dev/null || true)"
		fi

		maybe_ssh_cmd "$SOURCE_LOCAL" "$SOURCE_HOST" "$src_vmsync" \
			-update-role none -target-uri "$local_uri" -target-domain "$SOURCE_DOMAIN" \
			>/dev/null 2>&1 \
			|| warn "could not clear the source's replication role -- do it by hand: vmsync -update-role none -target-uri $local_uri -target-domain $SOURCE_DOMAIN"
		# Through clear_target_promotion rather than a bare -update-role: this
		# target was promoted, so it carries the durable last_promoted_at that
		# -update-role=target is now refused on. That helper does the demote,
		# the release and the retarget in the one order that works.
		clear_target_promotion \
			|| warn "could not put the target back to role=target -- do it by hand, or every later sync into it will be refused; see the three commands warn_target_still_promoted prints"

		if [ "$src_state" = running ]; then
			local now_state
			now_state="$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)"
			if [ "$now_state" != running ]; then
				log "   starting the source domain again (this stage shut it down)"
				virsh_uri "$SOURCE_URI" start "$SOURCE_DOMAIN" >/dev/null 2>&1 \
					|| warn "could not start '$SOURCE_DOMAIN' again -- start it by hand"
			fi
		fi
	}
	trap 'fence_agent_cleanup' EXIT

	# --- baseline ------------------------------------------------------------
	bench_sync "$sc" baseline -reinit
	if [ "$RUN_RC" != 0 ]; then
		warn "baseline full sync failed (see $RUN_LOG) -- aborting stage 7 before anything is promoted$(bench_sync_hint)"
		# Recorded on the way out: a stage that returns non-zero without a
		# row leaves its report section with nothing to show while the
		# summary table above it says FAIL.
		results_row "$CSV" "$sc" stood-down 1 "" "" "" "" "" "FAIL the baseline full sync failed"
		return 1
	fi

	local src_ref
	src_ref="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replica_source)"
	if [ -n "$src_ref" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the sync recorded a replica_source to fence against" "$fo_ok" "got '$src_ref'"

	# --- promote, arming a fence --------------------------------------------
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" promote-fenced \
		-promote -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN" \
		-promote-mode forced -fence-source -promoted-by bench-harness -start
	if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "promote with -fence-source succeeds" "$fo_ok" "exit $RUN_RC see $RUN_LOG"

	local fence_id
	fence_id="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" fence_id)"
	if [ -n "$fence_id" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the promotion armed a fence" "$fo_ok" "fence_id empty"

	# The fence requires the promoted domain to be RUNNING: stopping the
	# source while nothing serves would leave zero copies up.
	local tgt_state
	tgt_state="$(dom_state "$TARGET_URI" "$TARGET_DOMAIN" 2>/dev/null || true)"
	if [ "$tgt_state" = running ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the promoted copy is running, which the fence requires" "$fo_ok" "got '$tgt_state'"

	# --- 7g: a LIVE promoted copy cannot be relabelled out from under itself --
	#
	# This stage is the only place on the harness where a promoted domain is
	# actually RUNNING and carrying an armed fence, which makes it the only place
	# the CI-36 guard can be exercised at all: SetReplicationRole reads the
	# domain's runtime state, and no unit test can reach that read.
	#
	# Three assertions, and the third is the one that matters most. The refusal
	# alone would be satisfied by a build that refused everything.
	if [ "$DRY_RUN" != yes ] && [ "$tgt_state" = running ]; then
		vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" relabel-live-refused \
			-update-role paused -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN"
		if [ "$RUN_RC" != 0 ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "-update-role=paused is refused on a RUNNING promoted copy" "$fo_ok" \
			"exit $RUN_RC -- recording a serving copy as an administratively paused replica is the misclick CI-36 is about, and the same write discards the fence against the source it displaced; see $RUN_LOG"

		local live_role live_fence
		live_role="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"
		if [ "$live_role" = promoted ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the refused relabel left the role untouched" "$fo_ok" \
			"role is '$live_role' -- a refusal that half-applied would be worse than none"

		live_fence="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" fence_id)"
		if [ "$live_fence" = "$fence_id" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the refused relabel left the armed fence intact" "$fo_ok" \
			"fence_id is '$live_fence', was '$fence_id' -- the token is the credential that authorises stopping the displaced source, and no role change restores it"

		# And the exemption, which is what keeps this a gate rather than a wall:
		# `source` says the same thing `promoted` does about a running copy, so it
		# is accepted -- and it is the one transition that KEEPS the token, because
		# the arrangement the token describes is still in force.
		vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" relabel-live-source \
			-update-role source -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN"
		if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "-update-role=source IS accepted on a RUNNING promoted copy" "$fo_ok" \
			"exit $RUN_RC -- refusing this would close the one route that keeps the data, which every served-live refusal points at; see $RUN_LOG"

		live_fence="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" fence_id)"
		if [ "$live_fence" = "$fence_id" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "promoted->source KEEPS the armed fence" "$fo_ok" \
			"fence_id is '$live_fence', was '$fence_id' -- this end alone was rewritten, so the domain it displaced still calls itself a source and the arrangement the token describes is still in force"

		# Back to promoted for the rest of the stage, which is all about the fence
		# firing against the source. -update-role promoted writes no promotion
		# record and strips nothing, so the token and the trace both survive it.
		vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" relabel-live-restore \
			-update-role promoted -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN"
		live_role="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"
		if [ "$live_role" = promoted ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "7g put the role back to promoted for the rest of the stage" "$fo_ok" \
			"role is '$live_role' -- everything below this needs a promoted target"
		if [ "$live_role" != promoted ]; then
			warn "7g could not restore replication_role=promoted on $TARGET_DOMAIN; the fence assertions below will not mean anything"
		fi
	else
		results_row "$CSV" "$sc" live_promoted_guard "" "" "" "" "" "" "SKIP the promoted target is not running"
	fi

	# --- the agents ----------------------------------------------------------
	log "starting a standalone agent on the source host (schedule disabled -- only its fence loop matters)"
	src_pid="$(agent_start "$SOURCE_HOST" "$SOURCE_LOCAL" "$SOURCE_AGENT_BIN" "$src_vmsync" "$SOURCE_DOMAIN" "$agent_dir" | tr -d "[:space:]")"
	if [ -n "$src_pid" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the source agent started" "$fo_ok" "no pid returned"

	if [ -n "${TARGET_AGENT_BIN:-}" ]; then
		log "starting a standalone agent on the target host too -- it must NOT fence the promoted domain"
		tgt_pid="$(agent_start "$TARGET_HOST" no "$TARGET_AGENT_BIN" "$TARGET_VMSYNC_BIN" "$TARGET_DOMAIN" "$agent_dir" | tr -d '[:space:]')"
	fi

	# --- wait for the fence to fire ------------------------------------------
	# The agent sweeps once immediately on startup, before its first tick, so
	# this is normally seconds rather than the 60s tick interval. The timeout
	# covers the guest's own shutdown, which is the slow part.
	local waited=0 limit="${FENCE_WAIT_SECONDS:-180}" state=""
	log "waiting up to ${limit}s for the source agent to fence '$SOURCE_DOMAIN'"
	while [ "$waited" -lt "$limit" ]; do
		state="$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)"
		[ "$state" = shutoff ] && break
		sleep 5
		waited=$((waited + 5))
	done

	if [ "$state" = shutoff ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the fence shut the displaced source down" "$fo_ok" \
		"source is '$state' after ${waited}s -- see $agent_dir/agent.log on $SOURCE_HOST"

	# --- and left it in the right state ---------------------------------------
	#
	# 'fenced', not 'paused'. They are separate roles, and 'fenced' is the one
	# nobody CHOSE -- asserting that specific word is what gives this check its
	# force. A single word covering both would leave it unable to tell a domain
	# a fence had stopped from one an operator had suspended by hand, and it
	# would pass on either.
	#
	# POLLED, not sampled once, and for the same reason the ledger's own done
	# check is: the domain reaching shutoff does not mean the fence has
	# finished.
	#
	# The role is written by the vmsync the agent shells out to, and only after
	# that process's own wait for the domain to stop returns -- a wait which
	# polls libvirt every 2s (libvirtsync.ShutdownDomain). The wait above polls
	# every 5s. So this harness routinely sees the domain stop before the
	# process that records WHY has noticed anything, and a source domain
	# carries no replication_role at all until a fence writes one, since
	# nothing on the sync path writes `source`. The read came back EMPTY and
	# the check reported a fence still being recorded as one never recorded:
	# "got role ''", on a run whose fence had worked (2026-11-05).
	#
	# The write also lands strictly BEFORE the agent rewrites its ledger record
	# to done, which the done poll below waits for as well -- so no wait here
	# can need to outlast that one. The two are spent one after the other,
	# though, so the worst case measured from the shutdown is their sum.
	if [ "$state" = shutoff ]; then
		# The ledger is what makes a fence single-use. Its presence here is
		# also what would stop a second attempt on the next sweep.
		#
		# FIRST, before the role wait below, so it still samples the ledger
		# within a second of the shutdown. The agent writes this record BEFORE
		# it shells out to vmsync, so its presence is a fact about the fence
		# starting, and reading it after a wait would make it a fact about the
		# fence starting at some point in the previous minute.
		local ledger
		ledger="$(run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "cat '$agent_dir/fences.json' 2>/dev/null || true")"
		case "$ledger" in
		*"$fence_id"*) fo_ok=0 ;;
		*) fo_ok=1 ;;
		esac
		fo_check "$sc" "the agent recorded the fence in its durable ledger" "$fo_ok" \
			"fence id '$fence_id' not found in $agent_dir/fences.json"

		# Defaults to the ledger wait, because this field is written on the way
		# to that record: an operator who raises one has raised the thing both
		# are waiting for. With its own fixed default, raising the ledger wait
		# for a slow host would leave this one at 60s and the role check would
		# fail first -- printing the very message this wait exists to stop.
		local src_role role_t0=$SECONDS
		local role_wait="${FENCE_ROLE_WAIT_SECONDS:-${FENCE_LEDGER_WAIT_SECONDS:-60}}"
		if src_role="$(meta_field_until "$SOURCE_URI" "$SOURCE_DOMAIN" replication_role fenced "$role_wait")"; then fo_ok=0; else fo_ok=1; fi
		# Elapsed, not the budget: the budget counts only the sleeping, and each
		# read is an ssh round trip on top of it. The sibling check below prints
		# measured time too, and two numbers side by side had better mean the
		# same thing.
		fo_check "$sc" "the fenced source is left fenced not merely stopped" "$fo_ok" \
			"role read '$src_role' after $((SECONDS - role_t0))s of polling, not 'fenced'. An empty value is also what an unreadable source gives, so check $agent_dir/agent.log on $SOURCE_HOST before concluding the fence recorded nothing -- and unrecorded, the next sync would start this domain replicating again"

		# Polled, not sampled once, because the domain reaching shutoff does
		# NOT mean the agent has finished.
		#
		# The agent writes its record as state=running BEFORE it shells out to
		# vmsync, and only rewrites it to done once that process has exited
		# (cmd/vmsync-agent/fence.go). The wait above breaks the moment libvirt
		# reports the domain shut off -- which happens while vmsync is still
		# running, since it goes on to pause replication afterwards. So reading
		# the ledger right then reliably catches the record mid-flight, still
		# saying running, and reports a working fence as a failure.
		#
		# That is exactly why the preceding check passed: the fence id is in
		# the ledger from the running-state write.
		local lwaited=0 llimit="${FENCE_LEDGER_WAIT_SECONDS:-60}" lstate=""
		while [ "$lwaited" -lt "$llimit" ]; do
			ledger="$(run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "cat '$agent_dir/fences.json' 2>/dev/null || true")"
			case "$ledger" in
			*'"state": "done"'* | *'"state":"done"'*) lstate=done; break ;;
			*'"state": "failed"'* | *'"state":"failed"'*) lstate=failed; break ;;
			esac
			sleep 2
			lwaited=$((lwaited + 2))
		done

		case "$lstate" in
		done) fo_ok=0 ;;
		*) fo_ok=1 ;;
		esac
		# "failed" is reported as itself rather than as a timeout: the agent
		# recording a failed fence is a real finding about the fence, and it
		# carries the reason.
		fo_check "$sc" "the ledger records the fence as done" "$fo_ok" \
			"ledger state after ${lwaited}s: ${lstate:-never reached a terminal state}; ledger: $(printf '%s' "$ledger" | tr -d '\n' | cut -c1-200)"

		# --- 7f: a fence that did not stop the domain must stay visible -------
		#
		# The state CI-07 was about, reached the safe way. A genuinely failed
		# ACPI shutdown needs a guest that ignores it, which cannot be staged
		# here -- but the state the agent must react to is "role=fenced AND the
		# domain is running", and `virsh start` produces exactly that, writing
		# no metadata at all. That is not a weaker test of the detector: the
		# detector reads those two facts and nothing else, and this is also a
		# real path into the state, because nothing clears a fenced domain's
		# autostart flag and a host reboot starts it again on its own.
		#
		# Against a pre-change binary every assertion below reads the opposite:
		# the sweep skipped the domain BECAUSE it was fenced, so no warning was
		# logged, vmsync_agent_fenced_running did not exist at all, and
		# vmsync_agent_split_brain_vms stayed at 0 with one VM live in two
		# places.
		local ametrics="$agent_dir/vmsync-agent.prom"
		local before_file
		before_file="$RUN_DIR/logs/${sc}.agent-metrics-before.prom"
		run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "cat '$ametrics' 2>/dev/null || true" >"$before_file" 2>/dev/null || true
		# Anchored on a series that is always present, so "the gauge is absent"
		# can never be satisfied by an empty or missing file.
		if prom_has "$before_file" vmsync_agent_domains_total; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the agent's metrics file is readable before the check" "$fo_ok" \
			"no vmsync_agent_domains_total in $ametrics on $SOURCE_HOST -- every assertion below would otherwise pass on a file that does not exist"

		if [ "$fo_ok" = 0 ]; then
			if [ "$(prom_first "$before_file" vmsync_agent_fenced_running_vms)" = 0 ]; then fo_ok=0; else fo_ok=1; fi
			fo_check "$sc" "the fenced-and-running gauge exists at zero while the fence holds" "$fo_ok" \
				"expected vmsync_agent_fenced_running_vms 0 with the source correctly fenced and stopped; a gauge that only appears once the estate is broken cannot carry a for: clause"

			# Start it again: fenced role, running domain, no metadata written.
			run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "virsh -c '$SOURCE_URI' start '$SOURCE_DOMAIN'" >/dev/null 2>&1 || true
			local fwaited=0 fstate=""
			while [ "$fwaited" -lt 60 ]; do
				fstate="$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)"
				[ "$fstate" = running ] && break
				sleep 2
				fwaited=$((fwaited + 2))
			done
			if [ "$fstate" = running ]; then fo_ok=0; else fo_ok=1; fi
			fo_check "$sc" "the fenced source can be started again for the check" "$fo_ok" \
				"the domain did not reach running after ${fwaited}s (state '$fstate'), so 7f could not be exercised"

			if [ "$fo_ok" = 0 ]; then
				local frole
				frole="$(vmsync_meta_field "$SOURCE_URI" "$SOURCE_DOMAIN" replication_role)"
				if [ "$frole" = fenced ]; then fo_ok=0; else fo_ok=1; fi
				fo_check "$sc" "starting the domain leaves its fenced role intact" "$fo_ok" \
					"role is '$frole' after virsh start -- 7f needs role=fenced AND running, and if a plain start rewrote the role the rest of this proves nothing"

				# One sweep interval plus one metrics write, generously.
				local awaited=0 after_file="$RUN_DIR/logs/${sc}.agent-metrics-after.prom" seen=""
				while [ "$awaited" -lt "${FENCE_WAIT_SECONDS:-120}" ]; do
					run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "cat '$ametrics' 2>/dev/null || true" >"$after_file" 2>/dev/null || true
					if [ "$(prom_first "$after_file" vmsync_agent_fenced_running_vms)" = 1 ]; then seen=yes; break; fi
					sleep 3
					awaited=$((awaited + 3))
				done
				if [ "$seen" = yes ]; then fo_ok=0; else fo_ok=1; fi
				fo_check "$sc" "a fence that left the domain running raises its own gauge" "$fo_ok" \
					"vmsync_agent_fenced_running_vms did not reach 1 within ${awaited}s of $SOURCE_DOMAIN running while marked fenced. This is the alarm for one VM live in two places, and before it existed the sweep skipped the domain precisely BECAUSE it was fenced -- see $after_file"

				if grep -q "vmsync_agent_fenced_running{.*vm=\"$SOURCE_DOMAIN\"" "$after_file" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
				fo_check "$sc" "the gauge names which VM is live twice" "$fo_ok" \
					"no vmsync_agent_fenced_running series for $SOURCE_DOMAIN -- the count says whether, this says which, and which is what an operator needs before touching anything"

				# And it must also keep the pre-existing split-brain alarm up,
				# which is the one operators already have rules for.
				if [ "$(prom_first "$after_file" vmsync_agent_split_brain_vms)" -ge 1 ] 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
				fo_check "$sc" "a failed fence still counts as split brain" "$fo_ok" \
					"vmsync_agent_split_brain_vms is $(prom_first "$after_file" vmsync_agent_split_brain_vms) -- the domain is live beside the promoted copy, so alerts already written against this series must keep firing"
			fi
		fi
	fi

	# --- the target's own agent must have left the promoted copy alone --------
	if [ -n "$tgt_pid" ]; then
		local tgt_after
		tgt_after="$(dom_state "$TARGET_URI" "$TARGET_DOMAIN" 2>/dev/null || true)"
		if [ "$tgt_after" = running ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the target's own agent did NOT fence the promoted copy" "$fo_ok" \
			"promoted domain is '$tgt_after' -- a fence sweep must skip anything whose role is not source"
	fi

	# Restore NOW rather than leaving it to the EXIT trap. The trap is the
	# safety net for a die or a Ctrl+C; if it were also the normal path, a
	# later stage in the same --stages list would run against a source that
	# is still shut off and `paused`, and the report would be written before
	# anything was put back.
	fence_agent_cleanup
	return 0
}

# --- verdicts ------------------------------------------------------------------

# Every stage but the matrix records its own PASS/FAIL/SKIP in the notes
# column, so a stage's verdict is derivable from results.csv rather than
# needing each stage to remember to report one. Stage 1 is the exception: it
# has no assertions, only timings, so its failure signal is a non-zero vmsync
# exit.
#
# NON_MATRIX_SCENARIOS is how the two are told apart. Stage 1's scenario names
# are generated from scenarios.conf and cannot be matched positively, so every
# other stage's names are listed here and Stage 1 is what is left.
# Prefixes rather than an exact list of every scenario name, so a new
# sub-scenario in an existing stage does not silently start counting as a
# Stage 1 transport run. "retention" was doing exactly that: its rows are not
# excluded by name, so every restore point check was being folded into the
# matrix verdict, and its one FAIL would have failed Stage 1 on any run that
# included both.
#
# "checksum" was doing it too, and worse than retention did: stage 13 fails a
# sync ON PURPOSE (13b's falsified digest must be refused), so any run passing
# --stages matrix,checksum reported Stage 1 as FAILED on the strength of a
# deliberate refusal in another stage. Stage 14's rows are already covered by
# the ^verify- prefix.
#
# commit-barrier, interrupted-reinit and journal are here for exactly that
# reason. The first two fail a sync on purpose as well -- one with
# -test=fail-last-disk, one with -test=die-writing-base -- so without them a
# run passing --stages matrix,commit-barrier or matrix,interrupted-reinit
# would report Stage 1 as FAILED on the strength of a deliberate kill in
# another stage. commit-barrier was missing when this line was last touched.
#
# leftovers, reinit-order, lock-lease, redefine-probe and reinit-orphan were
# missing for the same reason, and three of them fail a run on purpose too:
# stage 19 arms replica_incomplete and requires the next sweep to refuse,
# stage 20 requires a reinit to be refused for a running target, and stage 21
# requires a second driver to be refused the target's lock. Every one of those
# refusals is a non-zero vmsync exit in a row whose scenario Stage 1 was
# counting as one of its own transport runs -- so a full --stages all run
# reported Stage 1 as FAILED, with a count of "N of M vmsync runs exited
# non-zero" that no transport combination in the matrix table accounts for.
NON_MATRIX_SCENARIOS='^(generation$|verify-|reinit-after-failures$|ext-snapshot$|define-|failover$|fence-agent$|retention$|restore$|invert$|wedge$|checksum$|commit-barrier$|interrupted-reinit$|journal$|colocated$|leftovers$|reinit-order$|lock-lease$|redefine-probe$|reinit-orphan$|supervise$|exclude$|qmp-census$|ignore-disk$|no-helper$|source-job$|relay-keepalive$|frozen-start$|stop-signal$)'

# stage_pattern STAGE -> the regex matching that stage's scenario column.
# --- Stage 8: verify after a long incremental chain --------------------------
#
# Everything else here verifies a replica that was built moments ago by a
# single -reinit. This builds one the way a real deployment does -- dozens of
# incremental syncs, each carrying a real guest write -- and only then asks
# whether corruption is still detectable. Deliberately opt-in: it is the
# longest stage by a wide margin.
# --- Stage 8: verify after a long incremental chain --------------------------
#
# Everything else here verifies a replica that was built moments ago by a
# single -reinit. This builds one the way a real deployment does -- dozens of
# incremental syncs, each carrying real guest writes -- and corrupts it at a
# random point PART WAY THROUGH, so the copies that follow run over the damage
# exactly as they would in production.
#
# Two things about the shape are deliberate, and both were wrong in the first
# version of this stage:
#
#   - Every mode gets its OWN full chain. Healing after a tamper has to be a
#     full -reinit (an incremental sync re-copies only what the SOURCE's dirty
#     bitmap says changed, and the source never wrote to the corrupted region),
#     which destroys the chain. So a single chain followed by several
#     tamper/verify/heal attempts tests a deep chain exactly once and a
#     one-deep chain every time after -- while reporting all of them as if
#     they had tested the same thing.
#
#   - The corruption lands at a random copy, not after the last one. Bit rot
#     does not wait for a sync window to close. Injecting it mid-chain asks a
#     question the end-of-chain version cannot: does the damage survive the
#     incremental syncs that follow it, and is it still detectable afterwards?
#
# Deliberately opt-in: it is by far the longest stage.
stage_verify_long() {
	log "=== Stage 8: -verify after a long incremental chain ==="

	local copies="${VERIFY_LONG_COPIES}"

	if [ "$DRY_RUN" != yes ]; then
		# The chain is only meaningful if the guest writes between copies,
		# and that needs a RUNNING guest with a usable agent. Without it this
		# stage would spend an hour proving that vmsync can copy nothing
		# twenty times -- so it skips rather than reporting a green result
		# that verified nothing.
		local src_state
		src_state="$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN")" || src_state="unknown"
		if [ "$src_state" != running ]; then
			warn "SKIP stage verify-long: source domain '$SOURCE_DOMAIN' is '$src_state', but this stage needs a running guest to dirty its own disk between copies"
			results_row "$CSV" verify-long precondition "" "" "" "" "" "" "SKIP source domain not running"
			return 0
		fi
		if [ "$GUEST_DIRTY" = yes ]; then
			# Waited for, not merely probed: if stage 7 ran earlier in this
			# same list it restarted the source seconds ago and the agent is
			# not up yet. On timeout, fall through to guest_exec_available
			# anyway -- it is the one that produces the message saying
			# WHICH of the two problems this is (no agent answering at all,
			# or an agent that answers but blocks guest-exec).
			wait_for_guest_agent || true
			if ! guest_exec_available; then
				warn "SKIP stage verify-long: $GUEST_EXEC_WHY"
				results_row "$CSV" verify-long precondition "" "" "" "" "" "" "SKIP guest-exec unavailable"
				return 0
			fi
		fi
		stage_needs_target_shutoff "$CSV" verify-long "stage verify-long" || return 0
	fi

	local target_path="" vsize=0 mode
	for mode in $VERIFY_LONG_MODES; do
		log "--- verify-long/$mode: building a fresh ${copies}-deep chain ---"

		# -force-clean, not a plain -reinit, and for the same reason
		# heal_target needs one: the PREVIOUS mode's round ended
		# with a -verify that found a difference, which records
		# verify_state=failed on the target domain -- and a domain carrying
		# that record refuses an ordinary sync and a plain -reinit alike,
		# deliberately, because a reinit recopies without proving the result.
		# With a plain -reinit this baseline is refused at preflight in ~0.3s
		# with mode=unknown from the second mode on, and the stage aborts
		# blaming -compress.
		bench_sync verify-long "${mode}-baseline" -force-clean
		if [ "$RUN_RC" != 0 ] && [ "$DRY_RUN" != yes ]; then
			warn "baseline full sync for verify-long/$mode failed (see $RUN_LOG) -- aborting stage 8$(bench_sync_hint)"
			return 1
		fi

		if [ "$DRY_RUN" != yes ] && [ -z "$target_path" ]; then
			target_path="$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$TAMPER_DISK_DEV")" || true
			[ -n "$target_path" ] || { warn "could not resolve target disk path for dev='$TAMPER_DISK_DEV' -- check TAMPER_DISK_DEV in $CONF"; return 1; }
			vsize="$(target_virtual_size "$target_path")" || true
			[ -n "$vsize" ] && [ "$vsize" -gt 0 ] 2>/dev/null \
				|| { warn "could not read the virtual size of $target_path on $TARGET_HOST via qemu-img info"; return 1; }
			log "target disk under test: $target_path ($vsize bytes) on $TARGET_HOST"
		fi

		# A round that gives up returns non-zero, and this is a bare
		# command under set -e, so without the guard the script would
		# end here -- before generate_report, which is exactly the
		# failure mode the return-instead-of-die conversion was for.
		verify_long_round "$mode" "$copies" "$target_path" "$vsize" || return 1
	done

	# One heal, at the end. Each round already begins with its own
	# -force-clean, which heals whatever the previous round left behind --
	# including the verify_state record its -verify wrote, which is precisely
	# why that baseline cannot be a plain -reinit any more. Only the last round
	# needs cleaning up after. (A round that gives up part-way skips this and
	# leaves the replica corrupted on purpose -- its message says so and says
	# to inspect it. The stage is marked FAIL and the report still prints.)
	heal_target verify-long final-heal "$target_path"
	return 0
}

# verify_long_round MODE COPIES PATH VSIZE -- one mode's full chain, with the
# corruption injected at a random point inside it.
verify_long_round() {
	local mode="$1" copies="$2" path="$3" vsize="$4"
	local i=1 tamper_at=0 moved=0 tampered=no outcome

	if [ "$DRY_RUN" != yes ]; then
		# Which copy the damage lands after. 1..copies, so it can fall
		# anywhere from "immediately, with every later copy running over it"
		# to "after the last one", and the draw is part of the seeded
		# sequence like every other.
		TAMPER_SEQ=$((TAMPER_SEQ + 1))
		tamper_at=$(($(rng_below "$copies") + 1))
		log "   this round's corruption lands after copy $tamper_at of $copies (seed $TAMPER_SEED)"
	fi

	while [ "$i" -le "$copies" ]; do
		if [ "$DRY_RUN" != yes ] && [ "$GUEST_DIRTY" = yes ]; then
			guest_dirty || warn "guest write $i/$copies failed -- this copy will carry less (or nothing) than intended"
		fi
		bench_sync verify-long "${mode}-copy-${i}"
		if [ "$DRY_RUN" != yes ]; then
			if [ "$RUN_RC" != 0 ]; then
				warn "incremental copy ${mode}-copy-${i} failed (see $RUN_LOG) -- the chain is broken, so nothing after it would mean anything"
				return 1
			fi
			[ "$(prom_sum "$RUN_PROM" vmsync_transferred_bytes)" -gt 0 ] && moved=$((moved + 1))

			if [ "$i" -eq "$tamper_at" ]; then
				stage_needs_target_shutoff "$CSV" verify-long "verify-long tamper" || return 0
				if draw_tamper "$vsize"; then
					log "   corrupting after copy $i at offset $TAMPER_OFF length $TAMPER_LEN"
					# mtime preserved, or the very next copy would die at
					# vmsync's mtime guard instead of running over the damage
					# the way a real incremental sync would.
					if ! tamper_target "$path" yes; then
						results_row "$CSV" verify-long "${mode}-verify-result" "" "" "" "" "" "" "SKIP the tamper could not be applied"
						heal_target verify-long "${mode}-tamper-heal" "$path"
						return 0
					fi
					tampered=yes
				else
					warn "SKIP verify-long/$mode: the configured tamper band does not fit inside a ${vsize}-byte disk"
					results_row "$CSV" verify-long "${mode}-verify-result" "" "" "" "" "" "" "SKIP tamper band does not fit the disk"
				fi
			fi
		fi
		i=$((i + 1))
	done

	if [ "$DRY_RUN" = yes ]; then
		# Still run the verify sync, so --dry-run prints every command line
		# this round would issue -- which is the whole point of --dry-run.
		bench_sync verify-long "${mode}-verify" "-verify=$mode"
		results_row "$CSV" verify-long "${mode}-verify-result" DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	# The chain has to have carried real data, or this is a ${copies}-long
	# sequence of no-ops and the verification below tests nothing.
	if [ "$moved" -eq 0 ]; then
		warn "FAIL: none of the $copies incremental copies in the $mode round transferred a byte -- the guest is not dirtying its disk, so this chain is $copies no-ops. Check that GUEST_DIRTY_PATH is writable inside the guest and that dd is reaching the disk."
		results_row "$CSV" verify-long "${mode}-chain" 1 "" "" "" "" "" "FAIL chain carried no data"
		return 0
	fi
	log "   $moved of $copies copies carried real data"
	results_row "$CSV" verify-long "${mode}-chain" 0 "" "" "" "" "" "PASS chain carried real data"

	[ "$tampered" = yes ] || return 0

	# Did the damage survive the copies that ran after it?
	#
	# It legitimately might not: an incremental sync re-copies every block the
	# source's dirty bitmap reports, so if the guest happened to write to the
	# same region the corruption sat in, a later copy overwrote it -- correctly
	# and by design. Verify would then find nothing, and scoring that as "verify
	# missed it" would be a false accusation against the code under test. This
	# is not a rare corner either: GUEST_DIRTY rewrites the same file every
	# round, so its blocks are exactly the ones most likely to be re-copied.
	if ! ssh_host_cmd "$TARGET_HOST" qemu-io -r -f qcow2 \
		-c "'read -P ${TAMPER_PATTERN} ${TAMPER_OFF} ${TAMPER_LEN}'" "'${path}'" >/dev/null 2>&1; then
		log "   SKIP: a later incremental copy overwrote the corrupted region, so there is nothing left for -verify=$mode to find"
		results_row "$CSV" verify-long "${mode}-verify-result" "" "" "" "" "" "" "SKIP corruption healed by a later copy"
		return 0
	fi

	bench_sync verify-long "${mode}-verify" "-verify=$mode"
	outcome="$(verify_outcome "$RUN_PROM")"
	case "$outcome" in
	RAN_MISMATCH)
		log "   PASS: -verify=$mode found the corruption after $((copies - tamper_at)) further incremental copies"
		results_row "$CSV" verify-long "${mode}-verify-result" 0 "" "" "" "" "" "PASS mismatch detected after a deep chain"
		;;
	RAN_CLEAN)
		warn "FAIL: -verify=$mode ran and found NOTHING, though the corruption at offset $TAMPER_OFF length $TAMPER_LEN was still present on disk immediately before the compare (reproduce with TAMPER_SEED=$TAMPER_SEED). See $RUN_LOG"
		results_row "$CSV" verify-long "${mode}-verify-result" 1 "" "" "" "" "" "FAIL mismatch NOT detected"
		;;
	*)
		warn "FAIL: -verify=$mode never reached its compare -- the run ended before verification ran, so nothing was verified (exit=$RUN_RC). See $RUN_LOG"
		results_row "$CSV" verify-long "${mode}-verify-result" 1 "" "" "" "" "" "FAIL verification never ran"
		;;
	esac
	return 0
}


# --- Stage 9: -retention (restore points on the target) ----------------------
#
# Every assertion here is about the target's filesystem, because that is where
# a restore point lives -- vmsync keeps no inventory of its own, deliberately
# (docs/design/restore-points.md explains why it cannot).
#
# The reflink assertion is the one worth reading twice. A restore point that is
# a full byte-for-byte copy would pass every other check in this stage: the
# directory would exist, the disk would be there, it would boot. It would just
# cost a whole replica per copy instead of sharing storage with it, and nothing
# would say so. So the space it actually consumed is measured, not assumed.
stage_retention() {
	log "=== Stage 9: -retention restore points ==="
	local sc=retention
	local fo_ok=0

	if [ "$DRY_RUN" = yes ]; then
		bench_sync "$sc" baseline -reinit "-retention=3,0"
		bench_sync "$sc" reflink-probe "-retention=3,0"
		bench_sync "$sc" within-interval "-retention=3,1h"
		bench_sync "$sc" prune-1 "-retention=2,0"
		bench_sync "$sc" auto-induce-1 "-reinit-after-failures=2" "-retention=2,0"
		bench_sync "$sc" auto-trigger "-reinit-after-failures=2" "-retention=2,0"
		bench_sync "$sc" reinit-sweep -reinit "-retention=2,0"
		fo_check "$sc" "a sync with -retention takes a restore point" 0
		return 0
	fi

	stage_needs_target_shutoff "$CSV" "$sc" "stage retention" || return 0
	reset_pair_state "$sc" || return 0
	require_target_syncable "$sc" || return 0

	# This TARGET DOMAIN's own store, not the shared directory above it.
	# Restore points are kept per target domain, and the directory this sits in
	# is shared with every other domain replicating into TARGET_DISK_PATH.
	local rp_dir
	rp_dir="$(rp_store_dir)"

	# Start from nothing, so every count below is this stage's own doing and
	# not a leftover from an earlier run.
	#
	# One store, never the shared root. Clearing the root would delete every
	# co-located replica's entire history -- which is the defect the per-domain
	# layout fixed, and a harness that did it would be reintroducing it on
	# whatever target it was pointed at.
	rp_clear_store

	# --- does the target support this at all? --------------------------------
	# An interval of 0 means "every sync", which is what a test wants: the
	# alternative is a stage that sleeps for hours.
	bench_sync "$sc" baseline -reinit "-retention=3,0"
	if [ "$RUN_RC" != 0 ]; then
		if grep -q "does not support reflink copies" "$RUN_LOG" 2>/dev/null; then
			warn "SKIP stage retention: $TARGET_DISK_PATH on $TARGET_HOST does not support reflink copies (needs XFS with reflink=1, or btrfs)"
			results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP target filesystem has no reflink support"
			return 0
		fi
		warn "baseline sync with -retention failed (see $RUN_LOG) -- aborting stage 9$(bench_sync_hint)"
		return 1
	fi

	local n
	n="$(rp_count "$rp_dir")"
	if [ "$n" = 1 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "a sync with -retention takes a restore point" "$fo_ok" \
		"expected exactly 1 in $rp_dir but found $n"
	if [ "$fo_ok" != 0 ]; then
		# Everything below reads that restore point. Without one they do not
		# fail informatively -- they fail SEVEN times for one cause, and two of
		# them PASS while proving nothing: the reflink check measures a
		# free-space delta, which is indistinguishable from zero when no copy
		# was made, and the "inspection leaves replication state untouched"
		# check is trivially true of an inspection that had nothing to inspect.
		# A vacuous pass is worse than a failure, so stop here with the one
		# thing an operator needs to look at, the way stage 16 does.
		warn "no restore point exists, so the remaining retention checks are skipped rather than reported as a wall of separate failures -- two of them would otherwise PASS on an empty store and prove nothing. Fix this first: check $RUN_LOG for what the sync said about -retention, and confirm the vmsync binary under test is built from this tree ($rp_dir is the per-domain layout; a binary predating it writes into $(rp_root) directly)"
		return 1
	fi

	# --- is it actually sharing storage? -------------------------------------
	# Measured across one more sync rather than inferred: if these were full
	# copies, the target's free space would fall by roughly the size of the
	# replica every time. A reflink costs a few metadata blocks.
	local tdisk disk_bytes free_before free_after used
	tdisk="$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$TAMPER_DISK_DEV")" || true
	if [ -n "$tdisk" ]; then
		disk_bytes="$(ssh_host_cmd "$TARGET_HOST" "qemu-img info --output=json '$tdisk'" 2>/dev/null \
			| awk -F: '/"actual-size"/ { gsub(/[^0-9]/, "", $2); print $2; exit }')"
	fi
	free_before="$(fs_free_bytes "$TARGET_HOST" "$TARGET_DISK_PATH")"
	bench_sync "$sc" reflink-probe "-retention=3,0"
	free_after="$(fs_free_bytes "$TARGET_HOST" "$TARGET_DISK_PATH")"

	if [ -z "${disk_bytes:-}" ] || [ -z "$free_before" ] || [ -z "$free_after" ]; then
		warn "SKIP the reflink space check: could not size the replica or read free space on $TARGET_HOST"
		results_row "$CSV" "$sc" reflink_shares_storage "" "" "" "" "" "" "SKIP could not measure"
	else
		used=$((free_before - free_after))
		# A tenth of the replica is a generous ceiling: a real copy costs the
		# whole thing and a reflink costs metadata, so the gap is orders of
		# magnitude. The slack absorbs whatever else on the host wrote during
		# the sync, and a negative figure (the host freed space) is fine too.
		if [ "$used" -lt $((disk_bytes / 10)) ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the restore point shares storage rather than copying the replica" "$fo_ok" \
			"the filesystem lost ${used}B taking a restore point of a ${disk_bytes}B replica -- a reflink should cost almost nothing"
	fi

	# --- the sidecar ---------------------------------------------------------
	local tag sidecar
	tag="$(rp_newest "$rp_dir")"
	sidecar="$(ssh_host_cmd "$TARGET_HOST" "cat '$rp_dir/$tag/status.json' 2>/dev/null || true")"
	case "$sidecar" in
	*'"verify"'*) fo_ok=0 ;;
	*) fo_ok=1 ;;
	esac
	fo_check "$sc" "the restore point records what is known about it" "$fo_ok" \
		"no verify state in $rp_dir/$tag/status.json: $(printf '%s' "$sidecar" | tr -d '\n' | tr ',' ';' | cut -c1-120)"

	# --- the interval is honoured -------------------------------------------
	local before_count after_count
	before_count="$(rp_count "$rp_dir")"
	bench_sync "$sc" within-interval "-retention=3,1h"
	after_count="$(rp_count "$rp_dir")"
	if [ "$after_count" = "$before_count" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "a sync inside the interval takes no new restore point" "$fo_ok" \
		"count went from $before_count to $after_count despite -retention=3,1h"

	# --- retention prunes to the count, oldest first -------------------------
	local oldest
	oldest="$(rp_oldest "$rp_dir")"
	bench_sync "$sc" prune-1 "-retention=2,0"
	bench_sync "$sc" prune-2 "-retention=2,0"
	after_count="$(rp_count "$rp_dir")"
	if [ "$after_count" = 2 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "retention prunes down to the configured count" "$fo_ok" \
		"expected 2 with -retention=2,0 but found $after_count"

	if rp_has "$rp_dir" "$oldest"; then fo_ok=1; else fo_ok=0; fi
	fo_check "$sc" "pruning removes the oldest restore point first" "$fo_ok" \
		"'$oldest' is still present after pruning to 2"

	# --- listing and cloning change nothing ----------------------------------
	# The phase 1 thesis: an operator can find out whether a restore point is
	# clean without touching replication state. If inspecting one moved
	# last_checkpoint, the next incremental sync would write its delta onto the
	# wrong baseline -- exactly the hazard this feature is designed around, and
	# one that would look like a clean sync right up until a promotion.
	local cp_before cp_after clone_dir="/var/tmp/vmsync-bench-clone.$$"
	cp_before="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
	tag="$(rp_newest "$rp_dir")"

	if vmsync_verb "$sc" list -list-restore-points; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "-list-restore-points reports them" "$fo_ok" "see $RUN_LOG"

	if vmsync_verb "$sc" clone -clone-restore-point "$tag" -clone-to "$clone_dir"; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "-clone-restore-point materialises the restore point" "$fo_ok" "see $RUN_LOG"

	if ssh_host_cmd "$TARGET_HOST" "for f in '$clone_dir'/*.qcow2; do qemu-img info \"\$f\" >/dev/null || exit 1; done" >/dev/null 2>&1; then
		fo_ok=0
	else
		fo_ok=1
	fi
	fo_check "$sc" "the clone is a readable qcow2" "$fo_ok" "qemu-img info failed on $clone_dir"

	cp_after="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
	if [ "$cp_before" = "$cp_after" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "inspecting a restore point leaves replication state untouched" "$fo_ok" \
		"last_checkpoint moved from '$cp_before' to '$cp_after' -- the next incremental sync would write onto the wrong baseline"

	ssh_host_cmd "$TARGET_HOST" "rm -rf '$clone_dir'" >/dev/null 2>&1 || true

	# --- an AUTOMATIC reinit must not take them ------------------------------
	#
	# The carve-out that matters most, and the only one here where being wrong
	# destroys data rather than disk space. -reinit-after-failures fires on a
	# failure count, and "syncs have been failing repeatedly" is uncomfortably
	# close to "something is wrong with the source" -- which is the exact
	# situation these copies exist for. An auto-reinit that swept them would
	# discard the operator's last good replica at the moment they most need it.
	#
	# Failures are induced the same way Stage 3 induces them: remove the
	# target's vmsync metadata, and every incremental sync refuses with an
	# unverifiable checkpoint chain. Those runs fail before they reach the
	# retention code, so they take no restore points of their own -- which is
	# what makes the count below a clean before/after.
	# The retention count here is deliberately far above the number of restore
	# points present, and that is what makes the assertion mean anything.
	#
	# With a tight count the triggering sync takes one of its own, retention
	# prunes the oldest to stay within the count, and a preserved restore point
	# disappears -- correctly, by policy, having never been touched by the
	# reinit. The check would then report "the automatic reinit did not preserve
	# them" for a run in which it did exactly that. Leaving room for every
	# existing point plus the new one means the ONLY thing that can remove one
	# is the sweep this check is about.
	local n_fail=2 i=1 tags_before keep_all=9
	tags_before="$(rp_list "$rp_dir")"
	if [ -z "$tags_before" ]; then
		warn "SKIP the auto-reinit check: no restore points survived to this point to preserve"
		results_row "$CSV" "$sc" auto_reinit_preserves "" "" "" "" "" "" "SKIP nothing to preserve"
	else
		virsh_uri "$TARGET_URI" metadata "$TARGET_DOMAIN" --uri "$VMSYNC_METADATA_URI" --remove --config >/dev/null 2>&1 \
			|| { warn "could not remove the target's vmsync metadata to induce failures -- aborting stage 9"; return 1; }

		while [ "$i" -le "$n_fail" ]; do
			bench_sync "$sc" "auto-induce-$i" "-reinit-after-failures=$n_fail" "-retention=$keep_all,0"
			if [ "$RUN_RC" = 0 ]; then
				warn "induced sync $i unexpectedly succeeded -- the auto-reinit check below may not exercise what it claims"
			fi
			i=$((i + 1))
		done

		bench_sync "$sc" auto-trigger "-reinit-after-failures=$n_fail" "-retention=$keep_all,0"

		if [ "$RUN_RC" = 0 ] && grep -q "threshold reached" "$RUN_LOG" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "-reinit-after-failures forces a reinit once the threshold is reached" "$fo_ok" \
			"exit $RUN_RC and no threshold message in $RUN_LOG -- the check below would then prove nothing"

		# Every tag that existed before the automatic reinit must still exist.
		# Not a count: the triggering sync takes one of its own, so the count
		# legitimately grows.
		local missing="" t
		for t in $tags_before; do
			rp_has "$rp_dir" "$t" || missing="$missing $t"
		done
		if [ -z "$missing" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "an automatic reinit preserves the existing restore points" "$fo_ok" \
			"gone after -reinit-after-failures fired:$missing -- retention was -retention=$keep_all,0 with only $(rp_count "$rp_dir") points present so pruning cannot account for this; the reinit swept them"

		if grep -q "keeping the existing restore points" "$RUN_LOG" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the automatic reinit says it kept them" "$fo_ok" \
			"no such warning in $RUN_LOG -- an operator would have no way to know they are now charged at full size"
	fi

	# --- an operator -reinit takes them with it ------------------------------
	before_count="$(rp_count "$rp_dir")"
	bench_sync "$sc" reinit-sweep -reinit "-retention=2,0"
	after_count="$(rp_count "$rp_dir")"
	# This very sync takes one of its own, so "swept" means the earlier ones
	# are gone rather than the directory being empty.
	if [ "$after_count" -lt "$before_count" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "an operator -reinit sweeps the restore points of the replica it replaces" "$fo_ok" \
		"count was $before_count before the reinit and $after_count after"

	return 0
}

# rp_count DIR -> how many PUBLISHED restore points are in DIR.
#
# Staging (".incomplete-") and unrecognised entries are excluded by the leading
# digit, which is what makes every count above an assertion about restore
# points rather than about directory contents.
rp_count() {
	ssh_host_cmd "$TARGET_HOST" "ls -1 '$1' 2>/dev/null | grep -c '^[0-9][0-9]*-' || true" | tr -d '[:space:]'
}

# rp_newest / rp_oldest -- sorted numerically, which works because a tag leads
# with the checkpoint instant precisely so it sorts.
rp_newest() {
	ssh_host_cmd "$TARGET_HOST" "ls -1 '$1' 2>/dev/null | grep '^[0-9][0-9]*-' | sort -n | tail -1 || true" | tr -d '[:space:]'
}

rp_oldest() {
	ssh_host_cmd "$TARGET_HOST" "ls -1 '$1' 2>/dev/null | grep '^[0-9][0-9]*-' | sort -n | head -1 || true" | tr -d '[:space:]'
}

rp_has() {
	[ -n "${2:-}" ] || return 1
	ssh_host_cmd "$TARGET_HOST" "test -d '$1/$2'" >/dev/null 2>&1
}

# rp_list DIR -> every published restore point tag, whitespace separated.
# Tags contain no spaces by construction (pkg/restorepoint refuses any
# checkpoint name that is not letters, digits, '.', '_' or '-'), so word
# splitting the result is safe.
rp_list() {
	ssh_host_cmd "$TARGET_HOST" "ls -1 '$1' 2>/dev/null | grep '^[0-9][0-9]*-' | sort -n || true" | tr '\n' ' '
}

# rp_root -> the SHARED restore point directory, which holds one subdirectory
# per target domain plus anything left flat in it by a pre-change vmsync.
#
# Nothing in this harness may rm -rf this path. It is shared by every target
# domain replicating into TARGET_DISK_PATH, and deleting it to get a clean slate
# would destroy a co-located replica's entire recovery history -- the same
# mistake stage 18 guards the engine against. Use rp_store_dir and clear one
# store.
# Resolves the same way journal_file does (bench.sh:6833), and for a sharper
# reason: an unset or empty TARGET_DISK_PATH made this print "/.vmsync-rp", so
# rp_clear_store ran `rm -rf '/.vmsync-rp/vm-<domain>'` as root on the target --
# an unguarded recursive remove one component below /. TARGET_DISK_PATH is not
# in the required-variable block and an empty value is only warned about, so
# that was reachable from a stock bench.conf with one line left blank.
#
# Returns nothing rather than a bare "/" prefix when the directory cannot be
# resolved at all, and every caller treats empty as "do not touch the target".
rp_root() {
	local dir="${TARGET_DISK_PATH:-}"
	[ -n "$dir" ] || dir="$(domain_disk_dir "$TARGET_URI" "$TARGET_DOMAIN")"
	[ -n "$dir" ] || return 0
	printf '%s/.vmsync-rp' "${dir%/}"
}

# rp_store_dir [DOMAIN] -> one target domain's own restore point directory.
#
# Defaults to TARGET_DOMAIN. The segment is "vm-" plus the same reversible
# encoding the journal path uses (journal_safe_key, which is util.SafeKey):
# there is deliberately no second encoder here, because a shell copy that
# disagreed with the Go one would make every count in this stage read the wrong
# directory and then report a retention bug that does not exist. Stage 18
# asserts the agreement end to end, against the directory vmsync creates.
rp_store_dir() {
	printf '%s/vm-%s' "$(rp_root)" "$(journal_safe_key "${1:-$TARGET_DOMAIN}")"
}

# rp_plant_point DIR TAG SOURCE -- create a restore point directory by hand,
# with a sidecar naming SOURCE, as a sync would have left it.
#
# Used to stand up a CO-LOCATED domain's history without running a second
# replication pair. What the per-domain layout has to guarantee is that this
# domain's sync does not read, prune or delete those directories -- and a
# planted set proves that as well as a real one while being deterministic,
# which a second pair racing the first would not be.
rp_plant_point() {
	local dir="$1" tag="$2" source="$3" at="${2%%-*}"
	ssh_host_cmd "$TARGET_HOST" "mkdir -p '$dir/$tag' && printf '%s' '{\"checkpoint\":\"vmsync-cpt-000001\",\"checkpoint_at\":$at,\"taken_at\":$at,\"source\":\"$source\",\"verify\":\"not-run\",\"disks\":[\"planted.qcow2\"]}' > '$dir/$tag/status.json'" >/dev/null
}

# rp_clear_store [DOMAIN] -- remove ONE domain's restore points, leaving every
# other domain's and anything flat in the shared root untouched.
rp_clear_store() {
	local dir
	dir="$(rp_store_dir "${1:-$TARGET_DOMAIN}")"
	# Refuses rather than guesses. This is a root `rm -rf` on the target, so an
	# unresolvable store directory must stop it, not shorten it: rp_root
	# returning nothing used to leave this removing a path rooted at /.
	# Three conditions, and the third is the one that matters: the path must
	# contain a /.vmsync-rp/ component AND have a real directory above it.
	# Requiring only the component still accepts "/.vmsync-rp/vm-<domain>",
	# which is precisely the path an empty TARGET_DISK_PATH produced.
	local above="${dir%%/.vmsync-rp/*}"
	if [ -z "$dir" ] || [ "${dir#*/.vmsync-rp/}" = "$dir" ] || [ -z "$above" ] || [ "$above" = "/" ]; then
		warn "refusing to clear a restore-point store at '$dir': it is not a .vmsync-rp store directory under a real target disk path. Set TARGET_DISK_PATH in $CONF."
		return 0
	fi
	ssh_host_cmd "$TARGET_HOST" "rm -rf '$dir'" >/dev/null 2>&1 || true
}

# fs_free_bytes HOST PATH -> free bytes on the filesystem holding PATH.
#
# df, never du. A reflink copy shares extents and du counts a shared extent
# once for EVERY file referencing it, so du would report a directory of restore
# points at many times its real cost -- and would make the check above claim a
# reflink had consumed a full copy.
fs_free_bytes() {
	ssh_host_cmd "$1" "df -B1 --output=avail '$2' 2>/dev/null | tail -1" | tr -d '[:space:]'
}

# vmsync_verb SCENARIO PHASE ARGS... -- run one standalone vmsync verb against
# the target, logged like any other run.
#
# Not bench_sync: these verbs copy nothing and need no source, and passing them
# -source-uri would misrepresent what they touch. That they work with only
# target-side flags is itself part of what this stage checks -- an operator
# reaching for a restore point may have a source that is gone.

# --- Stage 10: -restore-restore-point (rolling a replica back) ---------------
#
# Stage 9 proves restore points get taken. This proves one can be put back, and
# almost every assertion here is about a way that could go wrong QUIETLY.
#
# The one worth reading twice is "the next sync refuses". A restore rolls the
# replica's contents backwards while the source's checkpoint chain marches on,
# and nothing in vmsync's incremental path looks at disk content -- it compares
# a checkpoint NAME. So a restore that failed to invalidate the target's
# replication metadata would leave the next scheduled sync applying the source's
# newest delta onto six-hour-old data, exiting 0, with green metrics. That run
# would look identical to a healthy one. It is the single failure this whole
# feature is designed around, and it is checked here by running the sync for
# real and asserting both that it refused AND that the restored bytes are still
# on disk afterwards.
stage_restore() {
	log "=== Stage 10: -restore-restore-point ==="
	local sc=restore
	local fo_ok=0

	if [ "$DRY_RUN" = yes ]; then
		bench_sync "$sc" baseline -reinit "-retention=3,0"
		bench_sync "$sc" second "-retention=3,0"
		fo_check "$sc" "the assessment changes nothing" 0
		fo_check "$sc" "the restore rolls the replica back" 0
		fo_check "$sc" "the next sync refuses" 0
		return 0
	fi

	stage_needs_target_shutoff "$CSV" "$sc" "stage restore" || return 0
	reset_pair_state "$sc" || return 0
	require_target_syncable "$sc" || return 0

	# This target domain's own store. Cleared alone, never the shared directory
	# above it: that one holds every co-located replica's history too.
	local rp_dir
	rp_dir="$(rp_store_dir)"
	rp_clear_store

	# --- two restore points, with different contents between them ------------
	bench_sync "$sc" baseline -reinit "-retention=3,0"
	if [ "$RUN_RC" != 0 ]; then
		if grep -q "does not support reflink copies" "$RUN_LOG" 2>/dev/null; then
			warn "SKIP stage restore: $TARGET_DISK_PATH on $TARGET_HOST does not support reflink copies"
			results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP target filesystem has no reflink support"
			return 0
		fi
		warn "baseline sync failed (see $RUN_LOG) -- aborting stage 10$(bench_sync_hint)"
		return 1
	fi

	local replica rp_old rp_new
	replica="$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$TAMPER_DISK_DEV")" || true
	if [ -z "$replica" ]; then
		warn "SKIP stage restore: could not resolve the target disk path for dev='$TAMPER_DISK_DEV'"
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP target disk path unresolved"
		return 0
	fi
	rp_old="$(rp_newest "$rp_dir")"

	# Real guest writes, so the two restore points genuinely differ. Without
	# them an idle guest produces two byte-identical copies and every content
	# assertion below would pass without proving anything -- so their absence
	# is recorded as a SKIP rather than quietly weakening the stage.
	local contents_differ=yes
	# Same wait as stage 8, for the same reason: any stage in this list may
	# have restarted the source, and an unwaited agent turns a real assertion
	# into a silent SKIP.
	[ "$GUEST_DIRTY" = yes ] && { wait_for_guest_agent || true; }
	if [ "$GUEST_DIRTY" = yes ] && guest_exec_available; then
		guest_dirty || warn "guest write failed; the two restore points may end up identical"
	else
		contents_differ=no
	fi

	bench_sync "$sc" second "-retention=3,0"
	if [ "$RUN_RC" != 0 ]; then
		warn "second sync failed (see $RUN_LOG) -- aborting stage 10$(bench_sync_hint)"
		return 1
	fi
	rp_new="$(rp_newest "$rp_dir")"

	if [ -z "$rp_old" ] || [ -z "$rp_new" ] || [ "$rp_old" = "$rp_new" ]; then
		warn "SKIP stage restore: expected two distinct restore points, got '$rp_old' and '$rp_new'"
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP could not take two distinct restore points"
		return 0
	fi
	log "restore points: old=$rp_old new=$rp_new, replica=$replica"

	local disk_base old_copy new_copy
	disk_base="$(basename "$replica")"
	old_copy="$rp_dir/$rp_old/$disk_base"
	new_copy="$rp_dir/$rp_new/$disk_base"

	# A restore point must actually be a copy of the replica as it was. If this
	# fails, nothing below means anything.
	if files_same "$replica" "$new_copy"; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the newest restore point is a copy of the current replica" "$fo_ok" \
		"$replica and $new_copy differ"

	if [ "$contents_differ" = yes ]; then
		if files_same "$replica" "$old_copy"; then fo_ok=1; else fo_ok=0; fi
		fo_check "$sc" "the older restore point differs from the current replica" "$fo_ok" \
			"the guest writes between the two syncs did not reach the replica, so a rollback would be unobservable"
	else
		warn "SKIP the content-rollback assertions: guest-exec is unavailable, so both restore points hold identical data and a rollback could not be observed"
		results_row "$CSV" "$sc" content_rollback "" "" "" "" "" "" "SKIP guest-exec unavailable"
	fi

	# --- the assessment must change nothing ----------------------------------
	# -restore-restore-point without -force-restore is meant to be safe to run
	# against a production replica while deciding. If it wrote anything, the
	# operator's way of finding out what a restore would do would itself be the
	# restore.
	local cp_before role_before
	cp_before="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
	role_before="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"

	if vmsync_verb "$sc" assess -restore-restore-point "$rp_old"; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the assessment runs and reports" "$fo_ok" "see $RUN_LOG"

	if grep -q "$rp_old" "$RUN_LOG" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the assessment names the restore point it would apply" "$fo_ok" "see $RUN_LOG"

	# A restore replaces the replica's contents wholesale, which is the same
	# hazard a full copy carries, and it is armed the same way: the single
	# metadata write that happens between staging and swapping sets
	# replica_incomplete, and only the swap finishing withdraws it. Between
	# those two the disks are a mixture of two moments while the metadata
	# beside them names one coherent checkpoint -- so without the field a
	# half-swapped machine promotes with nothing to say it should not.
	#
	# The window is inside one process and cannot be sampled from outside, so
	# what is asserted here is the thing that CAN be: the plan the restore
	# applies before it touches a disk contains the field, and the assessment
	# says so. That matters on its own terms too -- the assessment is what an
	# operator reads before saying yes, and a promotion refusal arriving
	# unannounced mid-incident, on a domain they were told would be
	# promotable, is the one surprise this whole feature must not create.
	if grep -q 'replica_incomplete' "$RUN_LOG" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the assessment warns that the restore will arm a promotion refusal" "$fo_ok" \
		"replica_incomplete is not in the assessment's field list, so the restore either does not arm it -- leaving a half-swapped replica promotable -- or arms it without telling the operator it is about to. See $RUN_LOG"

	# Same assessment, without -target-disk-path. A restore refuses outright
	# without the target domain, so it can read the directory off the domain
	# instead -- and doing so uses the same rule the sync used to place the
	# restore points, which the flag only matches when it happens to name the
	# directory the disks are really in.
	if VERB_OMIT_DISK_PATH=yes vmsync_verb "$sc" assess-derived -restore-restore-point "$rp_old"; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the restore finds its restore points without -target-disk-path" "$fo_ok" \
		"it could not locate $rp_dir from the target domain's own disks -- see $RUN_LOG"

	if files_same "$replica" "$new_copy"; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the assessment leaves the replica untouched" "$fo_ok" \
		"$replica changed during an assessment that was supposed to write nothing"

	if [ "$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)" = "$cp_before" ] \
		&& [ "$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)" = "$role_before" ]; then
		fo_ok=0
	else
		fo_ok=1
	fi
	fo_check "$sc" "the assessment leaves replication metadata untouched" "$fo_ok" \
		"last_checkpoint or replication_role moved during an assessment"

	# --- role gating ---------------------------------------------------------
	# A domain failed over to and then shut down for maintenance passes every
	# runtime check there is: it is not running, its disks are there, its
	# metadata is intact. replication_role is the only thing that knows those
	# disks are live data rather than a replica.
	if vmsync_verb "$sc" role-set -update-role promoted >/dev/null 2>&1; then
		if vmsync_verb "$sc" role-refused -restore-restore-point "$rp_old" -force-restore; then
			fo_ok=1
		else
			fo_ok=0
		fi
		fo_check "$sc" "a restore is refused on a promoted domain" "$fo_ok" \
			"the restore was ALLOWED to overwrite a domain marked replication_role=promoted -- see $RUN_LOG"

		# And now the part the role cannot do.
		#
		# The refusal above rests on replication_role=promoted, and the first
		# thing anybody does with a promoted copy they want rid of is shut it
		# down -- which records `paused`. The restore gate deliberately PERMITS
		# paused, because rolling a paused replica back is the ordinary reason
		# the verb exists. So one operation turned the strongest refusal in this
		# stage into an allowance, and the copy that had been serving production
		# became restorable with nothing left on the domain to say otherwise.
		#
		# The durable record is what closes it. Asserted here rather than in
		# stage 6 because this is where a restore is actually attempted: stage 6
		# proves the record survives the demotion, and this proves that
		# surviving it changes the outcome.
		if vmsync_verb "$sc" demote-to-paused -update-role paused >/dev/null 2>&1; then
			if vmsync_verb "$sc" served-live-refused -restore-restore-point "$rp_old" -force-restore; then
				fo_ok=1
			else
				fo_ok=0
			fi
			fo_check "$sc" "a restore is still refused after the promoted copy is demoted to paused" "$fo_ok" \
				"the restore was ALLOWED over a copy that had been promoted, because shutting it down recorded 'paused' and the role gate permits paused -- -force-restore included; the disks it overwrote may have been the only copy of the data that was serving -- see $RUN_LOG"

			# The other half, and it is not optional: a refusal with no way past
			# it would make every replica that had ever been failed over
			# permanently unrestorable, which is a worse fault than the one
			# being fixed.
			if vmsync_verb "$sc" release-promotion -release-promotion >/dev/null 2>&1; then
				# Deliberately WITHOUT -force-restore: the assessment is
				# enough. Both gates run before it is printed, so a refusal
				# still refuses it, and this way the proof that the way back
				# opens does not itself replace the replica's disks -- which
				# would land in the middle of a stage whose own restore has not
				# run yet and whose later assertions compare these files.
				if vmsync_verb "$sc" restore-after-release -restore-restore-point "$rp_old"; then
					fo_ok=0
				else
					fo_ok=1
				fi
				fo_check "$sc" "and it is permitted again once the promotion is released" "$fo_ok" \
					"the restore was still refused after -release-promotion cleared the record, so there is no way back for any replica that has ever been failed over -- see $RUN_LOG"
			else
				warn "SKIP the release check: -release-promotion failed on the demoted copy"
				results_row "$CSV" "$sc" served_live_release "" "" "" "" "" "" "SKIP could not release the promotion"
			fi
		else
			warn "SKIP the served-live gate check: could not demote the promoted copy to paused"
			results_row "$CSV" "$sc" served_live_gate "" "" "" "" "" "" "SKIP could not demote to paused"
		fi

		clear_target_role "put replication_role back after the role gate check"
	else
		warn "SKIP the role gate check: could not set replication_role=promoted"
		results_row "$CSV" "$sc" role_gate "" "" "" "" "" "" "SKIP could not set the role"
	fi

	# --- the restore itself --------------------------------------------------
	local rp_checkpoint rp_checkpoint_at
	rp_checkpoint="$(rp_status_field "$rp_dir" "$rp_old" checkpoint)"
	rp_checkpoint_at="$(rp_status_field "$rp_dir" "$rp_old" checkpoint_at)"

	if vmsync_verb "$sc" restore -restore-restore-point "$rp_old" -force-restore; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the restore runs" "$fo_ok" "see $RUN_LOG"

	if [ "$contents_differ" = yes ]; then
		if files_same "$replica" "$old_copy"; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the replica now holds the restored point's contents" "$fo_ok" \
			"$replica does not match $old_copy after a restore that reported success"

		if files_same "$replica" "$new_copy"; then fo_ok=1; else fo_ok=0; fi
		fo_check "$sc" "the replica no longer holds what it held before" "$fo_ok" \
			"$replica still matches $new_copy, so nothing was actually rolled back"
	fi

	# The restore point must SURVIVE being restored, or an operator gets one
	# attempt: roll back to Tuesday, decide it is also bad, and Monday is gone
	# too. Restoring reflinks a copy rather than moving the original precisely
	# so this holds.
	if rp_has "$rp_dir" "$rp_old" && rp_has "$rp_dir" "$rp_new"; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "restoring consumes neither restore point" "$fo_ok" \
		"'$rp_old' or '$rp_new' is gone from $rp_dir after a restore"

	# --- the displaced contents ----------------------------------------------
	local aside
	aside="$(ssh_host_cmd "$TARGET_HOST" "ls -1 '${replica}'.vmsync-replaced-* 2>/dev/null | tail -1 || true" | tr -d '[:space:]')"
	if [ -n "$aside" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the displaced replica contents are kept" "$fo_ok" \
		"no ${replica}.vmsync-replaced-* on $TARGET_HOST, so the pre-restore contents are unrecoverable"

	if [ -n "$aside" ] && [ "$contents_differ" = yes ]; then
		if files_same "$aside" "$new_copy"; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the kept contents are what the replica held before the restore" "$fo_ok" \
			"$aside does not match $new_copy"
	fi

	# --- the metadata now describes the restored point -----------------------
	local got
	got="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"
	if [ "$got" = paused ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the restore pauses replication" "$fo_ok" \
		"replication_role is '$got', not 'paused' -- the next scheduled sync would overwrite the restored data"

	got="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
	if [ -n "$rp_checkpoint" ] && [ "$got" = "$rp_checkpoint" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "last_checkpoint names the restored point's checkpoint" "$fo_ok" \
		"last_checkpoint is '$got', the restore point's sidecar says '$rp_checkpoint'"

	got="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" checkpoint_at)"
	if [ -n "$rp_checkpoint_at" ] && [ "$got" = "$rp_checkpoint_at" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "checkpoint_at is rewound, so a promotion measures loss honestly" "$fo_ok" \
		"checkpoint_at is '$got', the restore point's sidecar says '$rp_checkpoint_at'"

	got="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" source_stopped_at_sync)"
	if [ -z "$got" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "source_stopped_at_sync is cleared" "$fo_ok" \
		"source_stopped_at_sync is still '$got' -- a promotion would report a VERIFIED zero data loss for rolled-back data"

	# The other end of the window the assessment announced. Every disk is
	# swapped and every one has an owner qemu can open, so the replica on
	# these files is the restore point entire -- and the refusal has to be
	# withdrawn, because a restore is very often done precisely in order to
	# promote. A field left standing here turns the deliberate rollback an
	# operator performed into a replica they then have to force past, with a
	# message about an interrupted copy that in fact completed.
	got="$(replica_incomplete "$TARGET_URI" "$TARGET_DOMAIN")"
	if [ -z "$got" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the restore withdraws its own promotion refusal once the swap is done" "$fo_ok" \
		"replica_incomplete is still '$got' after a restore that reported success -- this replica is healthy and -promote will refuse it until a sync clears the field, which a paused target first has to be taken out of pause to run"

	# The three fields pkg/failover reads as evidence that a sync landed. A
	# restore that cleared them would leave a replica that cannot be promoted
	# without -force-promote, which is the one thing an operator restores in
	# order to do.
	local ev_cp ev_sync ev_fail
	ev_cp="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
	ev_sync="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_sync_timestamp)"
	ev_fail="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" failure_count)"
	if [ -n "$ev_cp" ] && [ -n "$ev_sync" ] && [ "${ev_fail:-0}" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the restored replica still satisfies the promotion evidence checks" "$fo_ok" \
		"last_checkpoint='$ev_cp' last_sync_timestamp='$ev_sync' failure_count='$ev_fail' -- promoting would need -force-promote, and promoting is what a restore is for"

	# --- the whole point: the next sync must not silently corrupt it ---------
	#
	# -reinit-after-failures is passed deliberately, and it is not decoration.
	# A restored replica is paused, so every scheduled sync is refused -- and
	# if a refusal counted as a sync failure, the counter would climb on a
	# domain nobody is trying to sync, eventually reach the threshold, and
	# force a reinit that this same gate refuses. Worse, a non-zero
	# failure_count is itself one of the things that blocks a promotion, so
	# the replica an operator restored in order to promote would quietly stop
	# being promotable. The assertions below check the refusal AND that it
	# left no mark.
	bench_sync "$sc" next-sync "-reinit-after-failures=2"
	if [ "$RUN_RC" != 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the next ordinary sync refuses to run against a restored replica" "$fo_ok" \
		"a sync exited 0 against a replica whose contents were rolled back -- it applied a delta onto the wrong baseline and reported success. See $RUN_LOG"

	if [ "$contents_differ" = yes ]; then
		if files_same "$replica" "$old_copy"; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the restored contents survive the refused sync" "$fo_ok" \
			"$replica no longer matches $old_copy, so the refused sync still wrote to it"
	fi

	got="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" failure_count)"
	if [ "${got:-0}" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "a refused sync is not counted against the restored replica" "$fo_ok" \
		"failure_count is '$got' after one refused sync with -reinit-after-failures=2 -- refusals are being counted as sync failures, so a paused replica climbs to the threshold and stops being promotable"

	got="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"
	if [ "$got" = paused ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the refused sync leaves the pause in place" "$fo_ok" \
		"replication_role is '$got' after the refused sync, not 'paused'"

	# --- cleanup: hand the pair back the way the stage found it --------------
	# The role MUST be cleared before the healing -reinit, not after: a paused
	# target is refused at the sync's very first guard, so a reinit run while
	# it is still paused would fail without healing anything -- and the next
	# stage would inherit a paused target holding rolled-back contents.
	clear_target_role "clear replication_role=paused after the restore"
	bench_sync "$sc" heal -reinit
	if [ "$RUN_RC" != 0 ]; then
		warn "the healing -reinit after stage 10 did not succeed (see $RUN_LOG) -- the target is left holding restored (older) contents and paused/target role as last set. Inspect it before trusting later stages"
	fi
	ssh_host_cmd "$TARGET_HOST" "rm -f '${replica}'.vmsync-replaced-*" >/dev/null 2>&1 || true

	return 0
}

# clear_target_role WHY -- put the target back to a role that permits syncing.
#
# Tries vmsync first, because -update-role is what an operator would run and
# exercising it here is worth something. Falls back to virsh for the reason
# reset_pair_state gives at length: a harness that can only restore state
# through the code it is testing cannot recover when that code is broken, and
# the failure then surfaces two stages later as an unrelated-looking baseline
# error. Every stage after this one syncs into the target, and every one of them
# is refused while it is paused, so this must not be able to leave it that way.
#
# Removing the whole metadata block is heavier than clearing one field and is
# fine: the caller -reinits immediately afterwards, which writes it all back.
clear_target_role() {
	local why="$1"
	if vmsync_verb restore role-clear -update-role target >/dev/null 2>&1; then
		return 0
	fi
	warn "vmsync -update-role failed while trying to $why; removing the target's vmsync metadata with virsh instead, so later stages are not left refusing to sync into a paused target"
	virsh_uri "$TARGET_URI" metadata "$TARGET_DOMAIN" --uri "$VMSYNC_METADATA_URI" --remove --config >/dev/null 2>&1 \
		|| warn "that failed too -- $TARGET_DOMAIN on $TARGET_HOST is left with replication_role set and every later sync into it will be refused. Clear it by hand"
	return 0
}

# files_same PATH_A PATH_B -- are these two files byte-identical on the target?
#
# cmp, not md5sum: it short-circuits on the first differing byte, which is the
# common case for the "these must differ" assertions, and it needs no second
# round trip to compare digests. Both paths are on the target host, so this is
# one ssh call.
#
# Exits 0 for identical and non-zero for anything else INCLUDING a missing file,
# so every caller's failure message names the two paths -- a comparison that
# could not be made is not evidence of sameness.
files_same() {
	ssh_host_cmd "$TARGET_HOST" "cmp -s '$1' '$2'" >/dev/null 2>&1
}

# rp_status_field DIR TAG KEY -- one value out of a restore point's sidecar.
#
# sed rather than a JSON parser because jq is not in this harness's dependency
# list and adding one for six fields would be a poor trade. Status.Encode writes
# the sidecar with MarshalIndent, so every field really is on its own line in
# the "key": value shape this matches -- which is a fact about vmsync's own
# writer, not a hope about JSON in general.
rp_status_field() {
	ssh_host_cmd "$TARGET_HOST" "cat '$1/$2/status.json' 2>/dev/null || true" \
		| sed -n "s/^[[:space:]]*\"$3\":[[:space:]]*\"\{0,1\}\([^\",]*\)\"\{0,1\},\{0,1\}[[:space:]]*$/\1/p" \
		| head -1 | tr -d '[:space:]'
}


# --- Stage 13: pre-commit integrity check ------------------------------------
#
# The check hashes every chunk the copy reads, has vmsync-bridge-helper hash
# the same ranges back off the target, and refuses to commit an incremental
# sync's overlay if they disagree. It is ON by default whenever a matching
# helper is present, which makes it the single most important thing in this
# harness to have a NEGATIVE test for: a check that silently never fires is
# indistinguishable from a check that works, and every other stage would keep
# reporting PASS either way.
#
# Corrupting the data itself is not an option here. The check reads the target
# back between the copy and the commit, inside one vmsync process, so there is
# no moment an outside tamper could land in. What CAN be substituted from
# outside is the helper: vmsync invokes it by path (-bridge-helper-path), so a
# wrapper script that runs the real binary and then edits its reply exercises
# the whole comparison -- request, response, header check, digest comparison,
# and the failure handling -- without needing a fault injected into vmsync.
#
# Four sub-tests, each asking a question the others cannot:
#
#   13a checksum/clean   -- an ordinary sync says the check RAN and matched.
#                           Without this, the three below could all pass on a
#                           run where the check never happened.
#   13b checksum/mismatch-- a helper reporting one wrong digest must fail the
#                           run, and the overlay must be GONE while the base
#                           keeps its previous contents.
#   13c checksum/stale   -- a helper too old to emit a format header must be
#                           reported as version skew, NOT as a corrupt
#                           replica. This is the distinction that decides
#                           whether an estate reinits a healthy 50 GiB VM on
#                           false evidence after a partial upgrade.
#   13d checksum/off     -- -no-checksum must actually skip it, so the flag is
#                           a real escape hatch rather than a no-op.
#
# Not in the default stage list: 13b deliberately fails a sync, and all four
# temporarily replace the helper on the target host.

# CHECKSUM_SHIM_DIR holds the wrapper scripts on the TARGET host. Under /tmp
# rather than beside the real helper: this must never risk overwriting the
# operator's actual deployed binary, and vmsync is pointed at the wrapper by
# flag rather than the wrapper being installed over anything.
CHECKSUM_SHIM_DIR="/tmp/vmsync-bench-checksum-shim"

# checksum_real_helper -> the helper the shims wrap, which is the one every
# vmsync this harness launches is pointed at.
checksum_real_helper() {
	bridge_helper_path
}

# checksum_install_shim NAME AWK_PROGRAM -- writes a wrapper at
# $CHECKSUM_SHIM_DIR/NAME that runs the real helper and pipes its stdout
# through AWK_PROGRAM, then prints the wrapper's path.
#
# Only -checksum invocations are rewritten. The same binary also serves the
# bridge relay for -compress, and mangling that would break the transfer
# instead of the check -- so anything without -checksum is exec'd through
# untouched.
checksum_install_shim() {
	local name="$1" awk_prog="$2" real
	real="$(checksum_real_helper)"

	# Written with a quoted heredoc through run_shell_on so the target's
	# shell sees the script verbatim -- no local expansion of $@, $1 or the
	# awk program's own $2/$3 field references.
	#
	# "no" rather than a TARGET_LOCAL: there is no such setting, because this
	# harness runs alongside the SOURCE (SOURCE_LOCAL, default yes) and reaches
	# the target over ssh in every other place too.
	#
	# Three things in the script below are deliberate, and the first two were
	# learned the hard way:
	#
	# NOT "exec real | awk". exec applies to the LEFT SUBSHELL of a pipeline,
	# not to the shim, so control returned and the trailing exec ran the
	# helper a SECOND time -- against a stdin the first invocation had already
	# drained. Over ssh stdin is an unseekable pipe, so the second read got
	# EOF and the helper died with "no header line at all", which looked
	# exactly like a broken helper rather than a broken shim.
	#
	# A temp file rather than a pipe, so the helper's exit status is the
	# shim's. In "real | awk" the pipeline's status is awk's, and awk always
	# succeeds -- a genuinely failing helper would surface as an empty but
	# well-formed response, which vmsync reports as a plan mismatch instead
	# of the real error. pipefail would fix it too but is not POSIX sh.
	#
	# An explicit exit after handling -checksum, so nothing can fall through
	# to the pass-through exec below.
	run_shell_on "$TARGET_HOST" no "mkdir -p '$CHECKSUM_SHIM_DIR' && cat > '$CHECKSUM_SHIM_DIR/$name' <<'VMSYNC_SHIM_EOF'
#!/bin/sh
for a in \"\$@\"; do
	if [ \"\$a\" = -checksum ]; then
		out=\$(mktemp) || exit 1
		$real \"\$@\" >\"\$out\"
		rc=\$?
		if [ \"\$rc\" -ne 0 ]; then
			rm -f \"\$out\"
			exit \"\$rc\"
		fi
		awk '$awk_prog' <\"\$out\"
		rc=\$?
		rm -f \"\$out\"
		exit \"\$rc\"
	fi
done
exec $real \"\$@\"
VMSYNC_SHIM_EOF
chmod +x '$CHECKSUM_SHIM_DIR/$name'" >/dev/null || return 1

	printf '%s\n' "$CHECKSUM_SHIM_DIR/$name"
}

checksum_remove_shims() {
	[ "$DRY_RUN" = yes ] && return 0
	run_shell_on "$TARGET_HOST" no "rm -rf '$CHECKSUM_SHIM_DIR'" >/dev/null 2>&1 || true
}

# checksum_write_args -- echoes the extra vmsync args a sub-test needs so its
# sync actually WRITES something, and dirties the guest first when that is the
# route being used.
#
# The whole stage depends on this: with nothing to copy, the check never runs
# at all (see CHECKSUM_INCREMENTAL). Printing the args rather than running the
# sync keeps the four sub-tests free to add their own flags.
checksum_write_args() {
	if [ "$CHECKSUM_INCREMENTAL" = yes ]; then
		# A failure to dirty is not fatal -- the sync still runs, and the
		# sub-test's own "did the check happen" assertion is what reports
		# the resulting no-op honestly.
		guest_dirty || warn "could not dirty the guest; this sub-test's sync may find nothing to copy"
		return 0
	fi
	printf '%s\n' -reinit
}

# checksum_target_digest_of PATH -> a digest of the target replica's guest
# content, used to prove a refused run left the base alone.
#
# qemu-img's own map output rather than a checksum of the file: two qcow2
# files with identical guest content differ byte for byte, and this only has
# to detect "the base changed", for which the allocation map plus the disk
# size is enough and is far cheaper than reading the image.
checksum_target_digest_of() {
	ssh_host_cmd "$TARGET_HOST" "qemu-img map --output=json -U '$1' 2>/dev/null | md5sum" 2>/dev/null | awk '{print $1}'
}

stage_checksum() {
	log "=== Stage 13: pre-commit integrity check (digest exchange with the target) ==="

	local target_path=""
	if [ "$DRY_RUN" != yes ]; then
		stage_needs_target_shutoff "$CSV" checksum "stage checksum" || return 0
		if ! command -v awk >/dev/null 2>&1; then
			warn "SKIP stage 13: awk is required to build the helper shims"
			results_row "$CSV" checksum precondition "" "" "" "" "" "" "SKIP awk unavailable"
			return 0
		fi
	fi

	# CHECKSUM_INCREMENTAL decides how every sub-test below gets vmsync to
	# WRITE something, and that is the whole difficulty of this stage.
	#
	# The check only runs when a copy actually happened: copyAndCommit returns
	# early at "No changed extents selected, skipping copy" before the overlay
	# is even created, so on an idle source an incremental sync is a complete
	# no-op -- no digests, no exchange, the helper never invoked, and nothing
	# in the log either way. Assuming a baseline-then-incremental pair produces
	# a delta would leave all three interesting sub-tests silently testing
	# nothing against a quiet test VM.
	#
	# So: dirty the guest when the agent allows it, which gives a genuine
	# incremental and is the only way to reach the overlay-is-discarded
	# behaviour 13b wants. Failing that, fall back to -reinit, which always
	# writes the whole disk and still exercises the digest exchange, the
	# version check and the refusal -- just against a base image rather than
	# an overlay. Slower and narrower, but a real test rather than a vacuous
	# pass.
	CHECKSUM_INCREMENTAL=no
	# Stage 10's and stage 16's line with `[ "$DRY_RUN" != yes ] &&`
	# prepended. The prefix is not decoration: those two return early on
	# DRY_RUN so their copies never reach it, while this stage guards each
	# action inline and would otherwise make a --dry-run block for the whole
	# GUEST_AGENT_TIMEOUT pinging a guest it is never going to touch.
	#
	# This stage DEGRADES rather than skips, which is why the wait matters
	# more here than it looks: without it the sub-tests drop to -reinit and
	# the stage still reports PASS, so the overlay-discard behaviour 13b
	# exists to prove goes untested with only a note in two detail columns to
	# say so.
	[ "$DRY_RUN" != yes ] && [ "$GUEST_DIRTY" = yes ] && { wait_for_guest_agent || true; }
	if [ "$DRY_RUN" != yes ] && [ "$GUEST_DIRTY" = yes ] && guest_exec_available; then
		CHECKSUM_INCREMENTAL=yes
		log "guest-exec is available: sub-tests will dirty the guest and run genuine incrementals"
	elif [ "$DRY_RUN" != yes ]; then
		warn "sub-tests will use -reinit instead of incrementals: ${GUEST_EXEC_WHY:-guest dirtying is disabled (GUEST_DIRTY=no)}. The digest exchange, the version check and the refusal are all still tested; what is NOT is that a refused INCREMENTAL discards its overlay and leaves the base intact, which needs a real delta."
	fi

	bench_sync checksum baseline -reinit
	if [ "$RUN_RC" != 0 ] && [ "$DRY_RUN" != yes ]; then
		warn "baseline full sync failed (see $RUN_LOG) -- aborting stage 13$(bench_sync_hint)"
		return 1
	fi
	if [ "$DRY_RUN" != yes ]; then
		target_path="$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$TAMPER_DISK_DEV")" || true
	fi

	# Everything below installs shims on the target; make sure they go away
	# whichever way this stage ends.
	trap 'checksum_remove_shims' RETURN

	checksum_clean_subtest
	checksum_mismatch_subtest "$target_path"
	checksum_stale_helper_subtest
	checksum_disabled_subtest
	checksum_refusal_names_the_flag_subtest
	checksum_bridge_refusal_names_the_flag_subtest
	# Last, because it is the only sub-test whose corruption is REAL: on the
	# -reinit fallback there is no overlay to discard, so it leaves the base
	# damaged and heals after itself.
	checksum_real_corruption_subtest "$target_path"
	return 0
}

# 13a: the check must actually run on an ordinary sync and report a match.
#
# The load-bearing sub-test. If the check is silently disabled -- no helper,
# a version mismatch, a flag typo -- then 13b and 13c would pass for the wrong
# reason and this harness would certify an integrity check that does nothing.
checksum_clean_subtest() {
	log "--- 13a checksum/clean: an ordinary sync must run the check and match ---"

	local -a extra
	mapfile -t extra < <(checksum_write_args)
	if [ ${#extra[@]} -gt 0 ]; then
		bench_sync checksum clean "${extra[@]}"
	else
		bench_sync checksum clean
	fi
	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" checksum clean-result DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	if [ "$RUN_RC" != 0 ]; then
		warn "FAIL: an ordinary incremental sync failed with the integrity check enabled (exit=$RUN_RC) -- see $RUN_LOG"
		results_row "$CSV" checksum clean-result 1 "" "" "" "" "" "FAIL clean sync failed"
	elif grep -q 'pre-commit integrity check SKIPPED' "$RUN_LOG" 2>/dev/null; then
		warn "FAIL: the integrity check was SKIPPED, so nothing in this stage tests it. vmsync needs a vmsync-bridge-helper on $TARGET_HOST whose -version matches the vmsync being tested; see the log line for which it was. $RUN_LOG"
		results_row "$CSV" checksum clean-result 1 "" "" "" "" "" "FAIL check skipped (helper missing or version-mismatched)"
	elif grep -q 'checksum: target contents match what was sent' "$RUN_LOG" 2>/dev/null; then
		log "   PASS: the check ran and the target's digests matched"
		results_row "$CSV" checksum clean-result 0 "" "" "" "" "" "PASS check ran and matched"
	elif grep -q 'checksum: nothing written, skipping' "$RUN_LOG" 2>/dev/null; then
		# The copy ran but wrote nothing. Honest rather than a pass: the
		# check did not verify anything, and saying so is what keeps this
		# sub-test's own PASS meaningful.
		warn "SKIP: the copy found nothing to write, so the check had nothing to verify. See $RUN_LOG"
		results_row "$CSV" checksum clean-result "" "" "" "" "" "" "SKIP nothing written to check"
	elif grep -q 'No changed extents selected, skipping copy' "$RUN_LOG" 2>/dev/null; then
		# The sync returned before the copy even started, which is earlier
		# than the check lives -- so the log says nothing about it at all.
		# Named separately from the case above because the remedy differs:
		# this one is "the source is not changing", not "the check is broken".
		warn "SKIP: the sync found no changed extents and returned before any copy, so the check was never reached. Enable guest dirtying (GUEST_DIRTY=yes plus a working guest agent) or accept the -reinit fallback. See $RUN_LOG"
		results_row "$CSV" checksum clean-result "" "" "" "" "" "" "SKIP no changed extents, copy never ran"
	else
		warn "FAIL: the sync succeeded but said nothing about the integrity check either way -- neither a match, a skip, nor an absent delta. See $RUN_LOG"
		results_row "$CSV" checksum clean-result 1 "" "" "" "" "" "FAIL no checksum outcome in the log"
	fi
}

# 13b: a helper reporting one wrong digest must fail the run, remove the
# overlay, and leave the base as it was.
checksum_mismatch_subtest() {
	local base_path="$1" shim before after

	log "--- 13b checksum/mismatch: a single falsified digest must refuse the commit ---"

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" checksum mismatch-result DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	# Flip the digest on the FIRST data line only. One wrong block is the
	# case that actually matters -- a wholesale corruption would be caught by
	# almost anything, while a single block is what a real bad write looks
	# like. NR==1 is the format header and must pass through untouched, or
	# this would test the header path (13c) instead of the digest path.
	shim="$(checksum_install_shim mismatch 'NR==1 {print; next} NR==2 {print $1, $2, ($3+1); next} {print}')" || {
		warn "SKIP 13b: could not install the helper shim on $TARGET_HOST"
		results_row "$CSV" checksum mismatch-result "" "" "" "" "" "" "SKIP shim install failed"
		return 0
	}

	before="$(checksum_target_digest_of "$base_path")"

	local -a extra
	mapfile -t extra < <(checksum_write_args)
	if [ ${#extra[@]} -gt 0 ]; then
		bench_sync checksum mismatch -bridge-helper-path "$shim" "${extra[@]}"
	else
		bench_sync checksum mismatch -bridge-helper-path "$shim"
	fi

	after="$(checksum_target_digest_of "$base_path")"

	# Distinguish "the check did not fire" from "there was nothing to check".
	# Both leave RUN_RC at 0, and calling the second a FAIL would blame the
	# integrity check for an idle source.
	if grep -qE 'No changed extents selected, skipping copy|checksum: nothing written, skipping' "$RUN_LOG" 2>/dev/null; then
		warn "SKIP: this sync wrote nothing, so there were no digests to falsify and the check was never exercised. See $RUN_LOG"
		results_row "$CSV" checksum mismatch-result "" "" "" "" "" "" "SKIP nothing written, check not exercised"
		return 0
	fi

	if [ "$RUN_RC" = 0 ]; then
		warn "FAIL: the sync SUCCEEDED although the target reported a digest that does not match what was sent. The pre-commit integrity check did not fire, so a bad write would be committed silently. See $RUN_LOG"
		results_row "$CSV" checksum mismatch-result 1 "" "" "" "" "" "FAIL falsified digest not detected"
		return 0
	fi

	if ! grep -q 'do not match the bytes sent' "$RUN_LOG" 2>/dev/null; then
		warn "FAIL: the sync failed, but not with a digest mismatch -- so it failed for some other reason and this sub-test proved nothing. See $RUN_LOG"
		results_row "$CSV" checksum mismatch-result 1 "" "" "" "" "" "FAIL failed for another reason"
		return 0
	fi

	# Anything past here is INCREMENTAL-only. On the -reinit fallback there is
	# no overlay to discard and the base is legitimately rewritten from
	# scratch, so both remaining assertions would be meaningless -- and the
	# base-unchanged one would fail outright, blaming the check for doing
	# exactly what a full sync is supposed to do.
	if [ "$CHECKSUM_INCREMENTAL" != yes ]; then
		log "   PASS: the run failed on the digest mismatch (full-sync mode: no overlay to discard, so that half is untested here)"
		results_row "$CSV" checksum mismatch-result 0 "" "" "" "" "" "PASS mismatch refused (full sync; overlay discard untested)"
		return 0
	fi

	# The overlay must be gone. Its name is the base plus "_" plus the parent
	# checkpoint, so match on the prefix rather than trying to predict which
	# checkpoint this run used.
	local leftovers
	leftovers="$(ssh_host_cmd "$TARGET_HOST" "ls -1 '${base_path}'_* 2>/dev/null" 2>/dev/null || true)"

	if [ -n "$leftovers" ]; then
		warn "FAIL: the check refused the commit but LEFT the overlay behind: $(printf '%s' "$leftovers" | tr '\n' ' ') -- every failed run would leak a delta-sized file. See $RUN_LOG"
		results_row "$CSV" checksum mismatch-result 1 "" "" "" "" "" "FAIL overlay leaked on refusal"
	elif [ -n "$before" ] && [ "$before" != "$after" ]; then
		warn "FAIL: the check refused the commit but the base image CHANGED anyway (allocation map digest $before -> $after). A refused run must leave the replica exactly as it was. See $RUN_LOG"
		results_row "$CSV" checksum mismatch-result 1 "" "" "" "" "" "FAIL base changed despite refusal"
	else
		log "   PASS: the run failed on the digest mismatch, the overlay is gone, and the base is unchanged"
		results_row "$CSV" checksum mismatch-result 0 "" "" "" "" "" "PASS mismatch refused, overlay removed, base intact"
	fi
}

# 13e: the check must catch REAL corruption, not just a falsified reply.
#
# The sub-test that makes 13b mean something. 13b edits the helper's ANSWER, so
# it proves vmsync refuses a commit when told the digests disagree -- the
# plumbing. It cannot prove the check would notice actual wrong bytes, and the
# ways it could fail to are not exotic: vmsync hashing ranges other than the
# ones it wrote, the helper hashing the overlay's BACKING file instead of the
# overlay, an off-by-one in the range plan. Every one of those passes 13b and
# commits corruption in production.
#
# So this one corrupts the bytes for real, via -test=corrupt-before-checksum,
# which vmsync injects in the window between the copy finishing and the digest
# check reading it back -- a window nothing outside the process can reach. It
# writes inside a range the run actually wrote, because the check only hashes
# those: a fixed offset would fall outside the plan on any small incremental
# and sail through unnoticed, which would look like a pass.
#
# The assertion this adds over 13b is the important one: the corrupted bytes
# must NOT be in the base afterwards. That is checked directly, by reading the
# exact offset vmsync logged back off the base and requiring the pattern NOT to
# be there -- stronger than 13b's allocation-map digest, which would miss an
# in-place overwrite of already-allocated clusters.
checksum_real_corruption_subtest() {
	local base_path="$1" off len line heal=no

	log "--- 13e checksum/real-corruption: genuinely wrong bytes on the target must be caught ---"

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" checksum real-corruption-result DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	local -a extra
	mapfile -t extra < <(checksum_write_args)
	if [ ${#extra[@]} -gt 0 ]; then
		bench_sync checksum real-corruption -test=corrupt-before-checksum "${extra[@]}"
	else
		bench_sync checksum real-corruption -test=corrupt-before-checksum
	fi

	# Same distinction 13b draws, and for the same reason: an idle source that
	# copied nothing is not a failure of the integrity check. vmsync refuses
	# the fault outright in that case, so the message is its own.
	if grep -qE 'No changed extents selected, skipping copy|checksum: nothing written, skipping|there is no hashed range to corrupt' "$RUN_LOG" 2>/dev/null; then
		warn "SKIP: this sync wrote nothing, so there was no hashed range to corrupt and the check was never exercised. See $RUN_LOG"
		results_row "$CSV" checksum real-corruption-result "" "" "" "" "" "" "SKIP nothing written, check not exercised"
		return 0
	fi
	if grep -q 'needs qemu-io on the target host' "$RUN_LOG" 2>/dev/null; then
		warn "SKIP: the target host has no qemu-io, so the fault could not be injected. See $RUN_LOG"
		results_row "$CSV" checksum real-corruption-result "" "" "" "" "" "" "SKIP qemu-io missing on the target"
		return 0
	fi

	if [ "$RUN_RC" = 0 ]; then
		warn "FAIL: the sync SUCCEEDED although vmsync had written garbage into the image it was about to check. This is the failure 13b cannot see: the check reacts to a falsified REPLY but does not notice genuinely wrong BYTES, so a real bad write would be committed silently. See $RUN_LOG"
		results_row "$CSV" checksum real-corruption-result 1 "" "" "" "" "" "FAIL real corruption not detected"
		return 0
	fi
	if ! grep -q 'do not match the bytes sent' "$RUN_LOG" 2>/dev/null; then
		warn "FAIL: the sync failed, but not with a digest mismatch -- so it failed for some other reason and this sub-test proved nothing. See $RUN_LOG"
		results_row "$CSV" checksum real-corruption-result 1 "" "" "" "" "" "FAIL failed for another reason"
		return 0
	fi

	# Everything past here is INCREMENTAL-only, exactly as in 13b: the -reinit
	# fallback writes the base directly, so there is no overlay to discard and
	# the base is legitimately left corrupted. That case heals on the way out.
	if [ "$CHECKSUM_INCREMENTAL" != yes ]; then
		log "   PASS: real corruption was detected (full-sync mode: no overlay, so the base is genuinely damaged and will be healed)"
		results_row "$CSV" checksum real-corruption-result 0 "" "" "" "" "" "PASS real corruption detected (full sync; base damaged, healed)"
		heal_target checksum real-corruption-heal "$base_path"
		return 0
	fi

	# The offset vmsync chose, taken from its own log rather than guessed: it
	# comes from the digest plan and is different every run.
	#
	# WHICH disk carries it is not predictable on a multi-disk domain, and
	# that is not a flaw in the fault: every disk injects inside its own
	# worker, the workers race, and the first one to reach the digest check
	# fails the whole run before the others get that far. On hap01l the 2MiB
	# delta on vdb beats the 89-extent delta on vda every time. Filtering the
	# log by a base chosen in advance therefore found nothing whenever the
	# race went to another disk, and the sub-test skipped without asserting.
	#
	# So the disk is read OUT of the injection line instead of imposed on it:
	# whichever disk won, that is the one whose base must not contain the
	# pattern. The overlay is named "<base>_<parent checkpoint>", so stripping
	# that suffix gives the base to check.
	line="$(grep 'deliberately corrupting' "$RUN_LOG" 2>/dev/null | head -1 || true)"
	if [ -z "$line" ]; then
		warn "SKIP: the run refused the commit, but no injection line was found in the log at all, so no base can be checked at the corrupted offset. See $RUN_LOG"
		results_row "$CSV" checksum real-corruption-result 0 "" "" "" "" "" "PASS real corruption detected (no injection line logged)"
		return 0
	fi
	local hit_overlay hit_base
	hit_overlay="$(printf '%s' "$line" | sed -n 's/.*[[:space:]]image=\([^ ]*\).*/\1/p')"
	# BOTH NAME SHAPES. The overlay is "<base>_<parent checkpoint>", and a
	# checkpoint name carries a generation token now:
	# _vmsync-cpt-2610211430-a1b2-000001, not _vmsync-cpt-000001. Matching only
	# the digits made the substitution a no-op, hit_base equal to hit_overlay,
	# and the guard below fire -- so this stage returned before its qemu-io
	# read and recorded "PASS" without ever looking at a byte, which is the one
	# assertion 13c exists for and the one 13b cannot make.
	#
	# The token alternative is spelled out rather than loosened to .* because a
	# greedy wildcard here would eat a base whose own filename contains the
	# prefix, and the base is what gets read for the corrupted pattern.
	hit_base="$(printf '%s' "$hit_overlay" |
		sed -e 's/_vmsync-cpt-[0-9]\{10\}-[0-9a-f]\{4\}-[0-9]\{1,\}$//' -e 's/_vmsync-cpt-[0-9]\{1,\}$//')"
	if [ -z "$hit_overlay" ] || [ "$hit_base" = "$hit_overlay" ]; then
		# An incremental run that injected into something not named like an
		# overlay. Reporting it beats asserting against a path this did not
		# parse -- a wrong path makes qemu-io fail, which reads as a pass.
		# STOOD DOWN, not passed. This wrote rc 0 and a note beginning "PASS",
		# so a run that never read a byte of the base was indistinguishable in
		# the CSV from one that did -- and the byte-level read is the whole
		# point of this sub-test. SKIP in the status column is what the rest of
		# the harness uses for evidence it could not obtain (stage 22 does the
		# same), and it is what keeps an unparsed path from counting as proof.
		warn "SKIP: the injection line names '${hit_overlay:-<unparsed>}', which is not an overlay of the form <base>_<checkpoint>, so the base to check cannot be derived. The refusal itself was verified above; what could not be checked is that the bad bytes stayed out of the base. See $RUN_LOG"
		results_row "$CSV" checksum real-corruption-result SKIP "" "" "" "" "" "SKIP overlay path not parsable, so the base was never read"
		return 0
	fi
	log "   the injection landed on $hit_overlay; checking its base $hit_base"
	off="$(printf '%s' "$line" | sed -n 's/.*[[:space:]]offset=\([0-9]*\).*/\1/p')"
	len="$(printf '%s' "$line" | sed -n 's/.*[[:space:]]length=\([0-9]*\).*/\1/p')"

	# Every disk's overlay, not just the corrupted one's. Since the commit
	# barrier a refusal on ONE disk must discard the overlays of ALL of them,
	# so a leak on the disks that copied cleanly is exactly the regression
	# worth catching here, and checking only the failed disk would miss it.
	local leftovers="" tdev tpath found
	while read -r tdev; do
		[ -n "$tdev" ] || continue
		tpath="$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$tdev")" || true
		[ -n "$tpath" ] || continue
		found="$(ssh_host_cmd "$TARGET_HOST" "ls -1 '${tpath}'_* 2>/dev/null" 2>/dev/null || true)"
		[ -n "$found" ] && leftovers="${leftovers}${leftovers:+ }$(printf '%s' "$found" | tr '\n' ' ')"
	done < <(source_qcow_devs)

	if [ -n "$leftovers" ]; then
		warn "FAIL: the check refused the commit but LEFT overlay(s) behind: $leftovers -- every failed run would leak a delta-sized file, and since the commit barrier a refusal must discard the overlays of every disk, not just the one that failed. See $RUN_LOG"
		results_row "$CSV" checksum real-corruption-result 1 "" "" "" "" "" "FAIL overlay leaked on refusal"
		return 0
	fi

	# The direct assertion. `read -P` SUCCEEDS when the data matches the
	# pattern, so success here means the corruption reached the base and the
	# refusal did not protect it -- which is why the test is inverted.
	if [ -n "$off" ] && [ -n "$len" ] && ssh_host_cmd "$TARGET_HOST" qemu-io -r -t none -f qcow2 \
		-c "'read -P 0xa5 ${off} ${len}'" "'${hit_base}'" >/dev/null 2>&1; then
		warn "FAIL: the check refused the commit, but the corrupted pattern IS PRESENT in $hit_base at offset $off length $len -- the refusal did not stop the bad bytes reaching the replica, which is the one thing it exists to do. See $RUN_LOG"
		results_row "$CSV" checksum real-corruption-result 1 "" "" "" "" "" "FAIL corruption reached the base despite refusal"
		heal=yes
	else
		log "   PASS: real corruption was detected, no overlay was left behind, and $hit_base does not contain it at offset $off"
		results_row "$CSV" checksum real-corruption-result 0 "" "" "" "" "" "PASS real corruption refused, overlay removed, base clean at the corrupted offset"
	fi

	# Only when the replica may actually be damaged. On the passing path the
	# base was just proven untouched at the one offset that was written to, so
	# a full resync would cost a copy to fix nothing.
	if [ "$heal" = yes ]; then
		heal_target checksum real-corruption-heal "$hit_base"
	fi
}

# 13c: a helper too old to speak the format must be reported as SKEW, never as
# corruption.
#
# The most consequential distinction in the whole feature. Both failures stop
# the run, so a test that only checked the exit code would pass either way --
# what matters is which conclusion an operator draws. Told "version skew" they
# redeploy a binary; told "your replica does not match" they may reinit a
# perfectly good 50 GiB VM on evidence that was never about the data.
checksum_stale_helper_subtest() {
	local shim

	log "--- 13c checksum/stale: a headerless reply must read as version skew, not corruption ---"

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" checksum stale-result DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	# Drop the format header, which is exactly what a helper predating it
	# would produce: bare digest lines and nothing else.
	shim="$(checksum_install_shim stale 'NR==1 {next} {print}')" || {
		warn "SKIP 13c: could not install the helper shim on $TARGET_HOST"
		results_row "$CSV" checksum stale-result "" "" "" "" "" "" "SKIP shim install failed"
		return 0
	}

	local -a extra
	mapfile -t extra < <(checksum_write_args)
	if [ ${#extra[@]} -gt 0 ]; then
		bench_sync checksum stale -bridge-helper-path "$shim" "${extra[@]}"
	else
		bench_sync checksum stale -bridge-helper-path "$shim"
	fi

	if grep -qE 'No changed extents selected, skipping copy|checksum: nothing written, skipping' "$RUN_LOG" 2>/dev/null; then
		warn "SKIP: this sync wrote nothing, so no digest exchange happened and the header was never read. See $RUN_LOG"
		results_row "$CSV" checksum stale-result "" "" "" "" "" "" "SKIP nothing written, header not exercised"
		return 0
	fi

	if [ "$RUN_RC" = 0 ]; then
		warn "FAIL: the sync SUCCEEDED against a helper whose reply had no format header -- the version check is not being applied, so a mismatched helper's digests would be trusted. See $RUN_LOG"
		results_row "$CSV" checksum stale-result 1 "" "" "" "" "" "FAIL headerless reply accepted"
	elif grep -q 'do not match the bytes sent' "$RUN_LOG" 2>/dev/null; then
		warn "FAIL: a stale helper was reported as a DATA MISMATCH. This is the false-corruption case the format header exists to prevent: an operator would conclude the replica is bad and reinit it, when the only problem is an out-of-date binary on $TARGET_HOST. See $RUN_LOG"
		results_row "$CSV" checksum stale-result 1 "" "" "" "" "" "FAIL skew reported as corruption"
	elif grep -q 'digest format mismatch' "$RUN_LOG" 2>/dev/null; then
		log "   PASS: reported as a format/version mismatch rather than as a corrupt replica"
		results_row "$CSV" checksum stale-result 0 "" "" "" "" "" "PASS skew reported as skew"
	else
		warn "FAIL: the run failed, but named neither a format mismatch nor a data mismatch, so it is unclear what an operator would conclude. See $RUN_LOG"
		results_row "$CSV" checksum stale-result 1 "" "" "" "" "" "FAIL failed with an unclear reason"
	fi
}

# 13d: -no-checksum must genuinely skip the check.
#
# Cheap, and it guards the escape hatch. The check is on by default and
# requires a helper, so -no-checksum is what an operator reaches for when it
# is in the way; a flag that quietly does nothing would leave them stuck.
checksum_disabled_subtest() {
	log "--- 13d checksum/off: -no-checksum must skip the check ---"

	# Needs a writing sync like the others: "-no-checksum was honoured" is
	# only meaningful on a run that would otherwise have done the exchange.
	local -a extra
	mapfile -t extra < <(checksum_write_args)
	if [ ${#extra[@]} -gt 0 ]; then
		bench_sync checksum off -no-checksum "${extra[@]}"
	else
		bench_sync checksum off -no-checksum
	fi
	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" checksum off-result DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	if [ "$RUN_RC" != 0 ]; then
		warn "FAIL: -no-checksum made the sync fail (exit=$RUN_RC) -- see $RUN_LOG"
		results_row "$CSV" checksum off-result 1 "" "" "" "" "" "FAIL sync failed with -no-checksum"
	elif grep -q 'checksum: asking the target to hash' "$RUN_LOG" 2>/dev/null; then
		warn "FAIL: -no-checksum was passed but the target was asked for digests anyway -- the flag is not being honoured. See $RUN_LOG"
		results_row "$CSV" checksum off-result 1 "" "" "" "" "" "FAIL flag ignored"
	elif grep -q 'disabled by -no-checksum' "$RUN_LOG" 2>/dev/null; then
		log "   PASS: the check was skipped and the run said why"
		results_row "$CSV" checksum off-result 0 "" "" "" "" "" "PASS check disabled by flag"
	else
		warn "FAIL: -no-checksum neither ran the check nor said it was disabled, so what happened is unclear. See $RUN_LOG"
		results_row "$CSV" checksum off-result 1 "" "" "" "" "" "FAIL no explanation in the log"
	fi
}

# 13f: the refusal for a missing helper must NAME the escape hatch 13d proves
# works.
#
# The defect this exists for, found 2026-11-04 by an operator who concluded
# vmsync could no longer be used without the helper: the refusal named the
# binary to deploy and then said "avoid using features that need the helper"
# without saying which flag does that. -no-checksum's name appeared only in a
# DIFFERENT error -- the one for a helper that answered the version probe and
# then would not run -- so the message that stopped the run was the one message
# that did not mention the way past it. 13d proves the flag works; nothing
# proved an operator could find out it exists.
#
# No sync and no state: the probe runs before the target lock and before
# anything destructive, so this costs one SSH round trip either way.
#
# run_vmsync rather than bench_sync, and no -reinit, for 24d's reason in
# reverse: BENCH_SYNC_ARGS defaults to -compress, and a bridged run with no
# helper dies in nbdbridge.CheckRemote instead, which is a different refusal
# with a different message. The cost is that this run carries none of
# BENCH_SYNC_ARGS, so it may well die of something unrelated AFTER the gate --
# which is why what follows matches the line vmsync died ON rather than the
# refusal's words anywhere in the log.
checksum_refusal_names_the_flag_subtest() {
	local ended remarked

	log "--- 13f checksum/refusal: a missing helper must be refused in words that name -no-checksum ---"

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" checksum refusal-result DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	run_vmsync checksum refusal -bridge-helper-path /nonexistent/vmsync-bridge-helper

	# TWO greps, and the difference between them is the whole point. A gate
	# downgraded from a refusal to a warning prints the same words and syncs
	# anyway -- measured: matching the words alone passed that mutation. So
	# "ended" matches the error vmsync reports as the one it died of, and
	# "remarked" matches the words wherever they appear, which is what tells
	# a downgraded gate apart from an absent one.
	ended="$(grep -m1 'sync failed error=refusing to sync.*vmsync-bridge-helper' "$RUN_LOG" 2>/dev/null)"
	remarked="$(grep -m1 'refusing to sync.*vmsync-bridge-helper' "$RUN_LOG" 2>/dev/null)"

	if [ "$RUN_RC" = 0 ]; then
		warn "FAIL: the sync SUCCEEDED with no helper on the target and no -no-checksum, so a run that asked for the integrity check got a replica nothing compared against its source. See $RUN_LOG"
		results_row "$CSV" checksum refusal-result 1 "" "" "" "" "" "FAIL not refused at all"
	elif [ -z "$ended" ] && [ -n "$remarked" ]; then
		warn "FAIL: the missing helper was REMARKED ON rather than refused -- the words are in the log, the run carried on past them, and it died of something else afterwards. The check is on by default, so this run asked for it and would have committed a replica nothing compared against its source. The line was: $remarked"
		results_row "$CSV" checksum refusal-result 1 "" "" "" "" "" "FAIL refusal downgraded to a warning"
	elif [ -z "$ended" ]; then
		warn "FAIL: the run failed, but not on the missing helper and without mentioning it, so this sub-test reached nothing it tests -- either it died earlier for an unrelated reason, or that gate is gone. See $RUN_LOG"
		results_row "$CSV" checksum refusal-result 1 "" "" "" "" "" "FAIL refusal never reached"
	elif printf '%s' "$ended" | grep_q -- '-no-checksum'; then
		log "   PASS: refused, and the refusal named both ways on"
		results_row "$CSV" checksum refusal-result 0 "" "" "" "" "" "PASS refusal names -no-checksum"
	else
		warn "FAIL: refused for the missing helper, but the refusal never named -no-checksum -- so an operator who wanted a sync rather than a digest is sent to deploy a binary with no way to learn the flag exists. The line was: $ended"
		results_row "$CSV" checksum refusal-result 1 "" "" "" "" "" "FAIL refusal hides the -no-checksum remedy"
	fi
}

# 13g: the OTHER helper refusal must name the flag that required the helper,
# and name dropping it.
#
# Beside 13f rather than in the transport matrix because the two assert one
# property between them -- that a helper refusal names the way past itself --
# and they differ only in which way out exists. 13f's is a flag that turns the
# requirement off; this one's is a flag to stop passing. Neither refusal said
# so before 2026-11-05.
#
# This is a DIFFERENT gate from 13f's, which is the point: -no-checksum is
# evaluated first (cmd/vmsync/main.go, `case cfg.NoChecksum:`), so a bridged
# run never reaches helperMissingRefusal at all and is refused later by
# nbdbridge.CheckRemote. An operator who read 13f's refusal as "the helper is
# a checksum thing" would pass -no-checksum and be refused anyway.
#
# Costs no copy, but NOT free the way 13f is: this refusal lands after the
# target disk directories, the journal intent and the target run lock, so it
# is not the "last cheap moment" 13f's is. That ordering is recorded here
# because it is the reason this sub-test runs last in the stage.
checksum_bridge_refusal_names_the_flag_subtest() {
	local ended

	log "--- 13g checksum/bridge-refusal: a bridged run with no helper must be refused in words that name -compress ---"

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" checksum bridge-refusal-result DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	run_vmsync checksum bridge-refusal -compress -bridge-helper-path /nonexistent/vmsync-bridge-helper

	# Same two-grep shape as 13f, and for the same reason: the refusal has to
	# be what ENDED the run, not words that appear in its log.
	ended="$(grep -m1 'sync failed error=.*vmsync-bridge-helper' "$RUN_LOG" 2>/dev/null)"

	if [ "$RUN_RC" = 0 ]; then
		warn "FAIL: the sync SUCCEEDED with -compress and no helper on the target, so the NBD relay either ran without the binary that implements it or was silently dropped. See $RUN_LOG"
		results_row "$CSV" checksum bridge-refusal-result 1 "" "" "" "" "" "FAIL bridged run not refused"
	elif [ -z "$ended" ]; then
		warn "FAIL: the run failed but not on the helper, so this sub-test reached nothing it tests -- either it died earlier for an unrelated reason, or nbdbridge.CheckRemote no longer refuses. See $RUN_LOG"
		results_row "$CSV" checksum bridge-refusal-result 1 "" "" "" "" "" "FAIL bridge refusal never reached"
	elif printf '%s' "$ended" | grep_q -- '-compress'; then
		log "   PASS: refused, and the refusal named the flag that required the helper"
		results_row "$CSV" checksum bridge-refusal-result 0 "" "" "" "" "" "PASS bridge refusal names -compress"
	else
		warn "FAIL: refused for the helper, but the refusal never named -compress -- so an operator is told to deploy a binary without being told which of their own flags asked for it, or that dropping it is the other way on. The line was: $ended"
		results_row "$CSV" checksum bridge-refusal-result 1 "" "" "" "" "" "FAIL bridge refusal does not name its flag"
	fi
}


# --- Stage 12: a failed run must not wedge the next one ----------------------

# The regression this exists for, seen in production 2026-09-01: a run copied
# every disk successfully and then FAILED afterwards -- a failed -verify, in
# that case -- and every subsequent run then refused with
#
#   target file ... has an mtime ... newer than the last sync timestamp
#
# ...blaming an out-of-band writer that did not exist. last_sync_timestamp is
# written only by the whole-run success path, so the failed run left the disks
# freshly written and the timestamp stale, and each later refusal happened
# BEFORE the copy that would have moved it on. One failed verify wedged the
# pair permanently.
#
# The fix (replica_written_at, see docs/design/verify.md F2) records when
# vmsync last wrote each replica disk, independently of whether the run went
# on to succeed, stat'd on the TARGET's own clock so the comparison is
# same-clock and exact.
#
# This CANNOT be a unit test. It needs a real failed run that genuinely wrote
# to a real replica, and then a second real run to prove it is not refused --
# the whole bug lives in state persisted between two processes.
#
# -test=failure-define is what makes a run fail AFTER the copy has landed: it
# fails the target's redefine, which is the last step, so the disks are
# written and last_sync_timestamp is never recorded. That is precisely the
# shape of the original incident, reached deterministically instead of by
# corrupting anything.
# --- Stage 14: the recorded verification failure -----------------------------
#
# Stage 2 proves -verify NOTICES a corrupted replica. This stage proves the
# notice OUTLIVES the run that made it, which is a separate property and the
# one that actually protects an estate.
#
# The gap it closes: a successful sync rebuilds the target's definition from the
# SOURCE's XML, so every target-only field it does not explicitly write is lost.
# A mismatch found at 02:00 was therefore erased by the ordinary incremental at
# 03:00, and the promotion at 09:00 saw a replica with a clean record. Nobody
# was lied to exactly once -- the finding was in a log -- but nothing that
# decides anything could see it.
#
# So six assertions, in the order the state moves:
#   14a the finding is written to the target domain
#   14b an ordinary sync is REFUSED while it stands, and does not count as a
#       sync failure
#   14c a plain -reinit is refused too -- the non-obvious half, because a
#       reinit does recopy everything and so looks like a repair, but it never
#       verifies the result, so allowing it would move the replica from "known
#       bad" to "assumed good" while erasing the record that said otherwise
#   14d -verify-failure-reinit repairs it, and only a PASSING verify clears it
#   14e when the repair's OWN verify fails, vmsync stops rather than trying a
#       third time, and leaves the replica faulty for a human
#   14f a PROMOTION is refused while the finding stands -- the end every one of
#       the assertions above exists to serve, since promoting is the moment a
#       replica stops being a copy and starts being what users are talking to
#       -- and the override that gets past it says in its log what it overrode
#
# 14a-14d run off the tamper this stage applies; 14e cannot, because the repair
# recopies the whole replica and so heals any corruption staged from outside --
# that is what makes 14d pass. It brings its own fault instead
# (-test=corrupt-after-commit), which fires after each copy is committed, so both
# rungs of the ladder fail. 14f needs no fault of its own at all: it runs on the
# record 14e leaves standing, which is exactly the state a real estate finds its
# replica in the morning after a verification failed twice overnight.
stage_verify_failure() {
	log "=== Stage 14: a verification failure must outlive the run that found it ==="

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" verify-failure precondition DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	stage_needs_target_shutoff "$CSV" verify-failure "stage verify-failure" || return 0

	# -force-clean, not -reinit: this stage may be re-run after a previous
	# attempt left the record in place, and a plain -reinit would then be
	# refused by the very interlock under test -- so the baseline would fail
	# for the reason the stage exists to prove, which reads as a broken
	# harness rather than a working feature.
	bench_sync verify-failure baseline -force-clean
	if [ "$RUN_RC" != 0 ]; then
		warn "baseline full sync failed (see $RUN_LOG) -- aborting stage 14$(bench_sync_hint)"
		return 1
	fi

	local target_path vsize
	target_path="$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$TAMPER_DISK_DEV")" || true
	[ -n "$target_path" ] || { warn "could not resolve target disk path for dev='$TAMPER_DISK_DEV' -- check TAMPER_DISK_DEV in $CONF"; return 1; }
	vsize="$(target_virtual_size "$target_path")" || true
	[ -n "$vsize" ] && [ "$vsize" -gt 0 ] 2>/dev/null \
		|| { warn "could not read the virtual size of $target_path on $TARGET_HOST -- needed to keep a tamper inside the disk"; return 1; }

	# Whatever happens below, leave the pair clean: a stage that exits with the
	# replica still corrupted AND recorded faulty would make every later stage
	# measure this stage's damage. heal_target uses -force-clean, which is one
	# of the two things that gets past the record.
	trap 'heal_target verify-failure final-heal "$target_path"' RETURN

	# And an EXIT trap beside it, for the one sub-test that promotes: 14f.
	# RETURN does not fire on die or on a signal, which are exactly the cases
	# that would leave the target promoted -- and a promoted target does not
	# merely fail this stage, it makes the heal above a die() of its own,
	# because that heal is a sync and the role gate refuses syncs into a
	# promoted domain. Same shape as stages 6 and 7, guarded so it acts only
	# when 14f actually promoted and has not already put the role back.
	VF_PROMOTED=no
	VF_CLEANED=no
	verify_failure_promotion_cleanup() {
		[ "$VF_CLEANED" = yes ] && return 0
		VF_CLEANED=yes
		[ "$VF_PROMOTED" = yes ] || return 0
		if clear_target_promotion; then
			log "stage 14: the target is back to role=target"
		else
			warn_target_still_promoted
		fi
	}
	trap 'verify_failure_promotion_cleanup' EXIT

	if ! draw_tamper "$vsize"; then
		warn "SKIP stage 14: the configured tamper band does not fit inside a ${vsize}-byte disk"
		results_row "$CSV" verify-failure precondition "" "" "" "" "" "" "SKIP tamper band does not fit the disk"
		return 0
	fi
	log "   corrupting at offset $TAMPER_OFF length $TAMPER_LEN (seed $TAMPER_SEED)"
	if ! tamper_target "$target_path" yes; then
		results_row "$CSV" verify-failure precondition "" "" "" "" "" "" "SKIP the tamper could not be applied"
		return 0
	fi

	verify_failure_record_subtest || return 0
	verify_failure_refuses_sync_subtest
	verify_failure_refuses_reinit_subtest
	verify_failure_repair_subtest
	# Late, because it is the only sub-test that does not depend on the tamper
	# applied above -- it brings its own fault -- and because it deliberately
	# ends with the replica faulty for the RETURN trap to clean up.
	verify_failure_gives_up_subtest
	# Last, and running on what 14e leaves behind rather than on anything of
	# its own. 14d CLEARS the record the moment a verify passes, so this is
	# the only point after it where a fresh verify_state=failed is standing
	# to be promoted against. Running last also means the one thing it
	# changes -- the domain's role, briefly -- is put back with nothing but
	# the RETURN trap's heal behind it, so a restore that fails cannot turn
	# into another sub-test failing for a reason that is not its own.
	verify_failure_refuses_promote_subtest
	# Run the cleanup, THEN stand the trap down -- the order stages 6, 11 and
	# 16 all use. Disarming first threw the backstop away one line before the
	# thing that needs it: `return 0` fires the RETURN trap above, whose
	# heal_target is a -force-clean, and -force-clean deliberately does not
	# override the served-live gate. So if 14f promoted and could not put the
	# role back, that heal is refused and die()s, ending the whole run with
	# the pair still promoted.
	# Calling it here costs nothing in the ordinary case: the guard returns
	# at once unless VF_PROMOTED is still yes, i.e. unless 14f's own way back
	# failed.
	verify_failure_promotion_cleanup
	trap - EXIT
	return 0
}

# 14a: a -verify that ran and found a difference must record it on the target.
#
# The load-bearing sub-test. If nothing is written here, 14b/14c would "pass"
# by refusing nothing at all, and this stage would certify an interlock that
# does not exist. Returns non-zero to stop the stage, since every assertion
# below is about a record this one proves is there.
verify_failure_record_subtest() {
	log "--- 14a verify-failure/record: the mismatch must be written to the target domain ---"

	bench_sync verify-failure mismatch -verify=fast
	local outcome state failed_at
	outcome="$(verify_outcome "$RUN_PROM")"
	if [ "$outcome" != RAN_MISMATCH ]; then
		warn "FAIL: -verify=fast did not report a mismatch after the target was corrupted at offset $TAMPER_OFF length $TAMPER_LEN (outcome=$outcome, exit=$RUN_RC, reproduce with TAMPER_SEED=$TAMPER_SEED). Nothing below can be tested without a finding to record. See $RUN_LOG"
		results_row "$CSV" verify-failure mismatch-result 1 "" "" "" "" "" "FAIL no mismatch to record"
		return 1
	fi

	state="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" verify_state)"
	failed_at="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" verify_failed_at)"
	if [ "$state" != failed ]; then
		warn "FAIL: -verify found a mismatch but the target carries verify_state='$state' (wanted 'failed'). The finding died with the process: tonight's incremental will overwrite it and a promotion will see a clean replica. See $RUN_LOG"
		results_row "$CSV" verify-failure mismatch-result 1 "" "" "" "" "" "FAIL verify_state not recorded"
		return 1
	fi
	# Present and numeric. The date is what turns the record into a decision --
	# "failed 20 minutes ago" and "failed in March" are not the same call --
	# and a non-numeric value would render as garbage in the refusal message.
	if [ -z "$failed_at" ] || ! [ "$failed_at" -gt 0 ] 2>/dev/null; then
		warn "FAIL: verify_state was recorded but verify_failed_at='$failed_at' is not a unix timestamp, so neither the refusal nor a promotion assessment can say WHEN the replica went bad. See $RUN_LOG"
		results_row "$CSV" verify-failure mismatch-result 1 "" "" "" "" "" "FAIL verify_failed_at missing or not a timestamp"
		return 1
	fi

	log "   PASS: the finding was recorded (verify_state=failed, verify_failed_at=$failed_at)"
	results_row "$CSV" verify-failure mismatch-result 0 "" "" "" "" "" "PASS finding recorded on the target"
	return 0
}

# 14b: an ordinary sync must be refused while the record stands, and must not
# be counted as a sync failure.
#
# The refusal is what gives the record a lifetime -- without it the next sync
# rebuilds the definition and the finding is gone. The failure_count exemption
# matters for a reason that is easy to miss: a non-zero count is ITSELF reported
# by a promotion assessment, so counting this would stack a "may be stale"
# verdict on top of the "may be wrong" one that is the real finding, and an
# operator would see two problems where there is one.
verify_failure_refuses_sync_subtest() {
	log "--- 14b verify-failure/refuses-sync: an ordinary sync must be refused ---"

	# -reinit-after-failures so the counter is live at all: vmsync only records
	# a failure when it is set.
	bench_sync verify-failure refuse-sync -verify=fast -reinit-after-failures=5
	local state failures=0 details=""
	if [ "$RUN_RC" = 0 ]; then
		failures=$((failures + 1))
		details="the sync SUCCEEDED against a replica recorded as having failed verification, so the finding has been erased"
	elif ! grep -q 'does not permit syncing into this domain' "$RUN_LOG" 2>/dev/null; then
		failures=$((failures + 1))
		details="the sync failed (exit=$RUN_RC) but not with the recorded-verification-failure refusal, so it may have been stopped by something unrelated"
	fi
	# The refusal must not consume the record it is protecting.
	state="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" verify_state)"
	if [ "$state" != failed ]; then
		failures=$((failures + 1))
		details="${details}${details:+; }the refusal left verify_state='$state', so it cleared the very record it exists to enforce"
	fi
	if grep -q 'recorded sync failure in target metadata' "$RUN_LOG" 2>/dev/null; then
		failures=$((failures + 1))
		details="${details}${details:+; }the refusal was counted toward -reinit-after-failures, which can only climb (the reinit it would force is refused by this same gate) and blocks promotion on a replica whose real problem is already recorded"
	fi

	if [ "$failures" = 0 ]; then
		log "   PASS: the sync was refused, the record survived, and nothing was counted against the domain"
		results_row "$CSV" verify-failure refuse-sync-result 0 "" "" "" "" "" "PASS ordinary sync refused"
	else
		warn "FAIL: $details. See $RUN_LOG"
		results_row "$CSV" verify-failure refuse-sync-result 1 "" "" "" "" "" "FAIL $failures check(s) failed"
	fi
}

# 14c: a plain -reinit must be refused too.
#
# The half that looks wrong until it is spelled out. A reinit DOES recopy every
# byte, so it plausibly repairs the replica -- but it never verifies the result,
# so permitting it would take the domain from "known bad" to "assumed good,
# unverified" while deleting the record that said otherwise. That is precisely
# the state a promotion assessment exists to distrust, and it is why the two
# ways past are the one that re-proves the replica and the one that says out
# loud it is discarding a finding.
verify_failure_refuses_reinit_subtest() {
	log "--- 14c verify-failure/refuses-reinit: a plain -reinit must be refused as well ---"

	bench_sync verify-failure refuse-reinit -reinit -verify=fast
	local state failures=0 details=""
	if [ "$RUN_RC" = 0 ]; then
		failures=$((failures + 1))
		details="a plain -reinit SUCCEEDED, so the replica is now unverified with no record that it ever failed"
	elif ! grep -q 'does not permit syncing into this domain' "$RUN_LOG" 2>/dev/null; then
		failures=$((failures + 1))
		details="the -reinit failed (exit=$RUN_RC) but not with the recorded-verification-failure refusal"
	fi
	state="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" verify_state)"
	if [ "$state" != failed ]; then
		failures=$((failures + 1))
		details="${details}${details:+; }the refused -reinit left verify_state='$state'"
	fi

	if [ "$failures" = 0 ]; then
		log "   PASS: the plain -reinit was refused and the record survived"
		results_row "$CSV" verify-failure refuse-reinit-result 0 "" "" "" "" "" "PASS plain -reinit refused"
	else
		warn "FAIL: $details. See $RUN_LOG"
		results_row "$CSV" verify-failure refuse-reinit-result 1 "" "" "" "" "" "FAIL $failures check(s) failed"
	fi
}

# 14d: -verify-failure-reinit must repair the replica and clear the record.
#
# This one exercises the whole ladder rather than just the override, and it does
# so without any help from the harness. The record is present, so the run is
# allowed past it -- but the run itself is an ordinary INCREMENTAL, and an
# incremental copies only what the source's dirty bitmap says changed. The
# source never wrote to the tampered offset, so the corruption is still there
# and this run's own verify fails. That is what fires the ladder: a full recopy
# (which does overwrite the tampered bytes) and a second verify, which passes.
#
# So a pass here means: the override worked, the first verify failed, the recopy
# ran, the second verify passed, and only then was the record cleared.
verify_failure_repair_subtest() {
	log "--- 14d verify-failure/repair: -verify-failure-reinit must recopy, re-verify, and only then clear ---"

	bench_sync verify-failure repair -verify=fast -verify-failure-reinit
	local state failures=0 details=""
	if [ "$RUN_RC" != 0 ]; then
		failures=$((failures + 1))
		details="the repair run failed (exit=$RUN_RC) although a full recopy overwrites the tampered bytes and should verify clean"
	fi
	if ! grep -q 'attempting ONE full recopy and a second verification' "$RUN_LOG" 2>/dev/null; then
		failures=$((failures + 1))
		details="${details}${details:+; }the ladder never fired -- the run got past the record but nothing recopied, so a pass here would mean the flag is a plain override rather than a repair"
	fi
	state="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" verify_state)"
	if [ -n "$state" ]; then
		failures=$((failures + 1))
		details="${details}${details:+; }the repair verified clean but left verify_state='$state', so this replica stays unsyncable forever and only -force-clean can free it"
	fi

	if [ "$failures" = 0 ]; then
		log "   PASS: the ladder recopied, re-verified, and cleared the record"
		results_row "$CSV" verify-failure repair-result 0 "" "" "" "" "" "PASS repaired and record cleared"
	else
		warn "FAIL: $details. See $RUN_LOG"
		results_row "$CSV" verify-failure repair-result 1 "" "" "" "" "" "FAIL $failures check(s) failed"
	fi
}

# 14e: after the repair's OWN verify fails, vmsync must stop and leave the
# replica faulty -- not try a third time.
#
# The headline behaviour of the whole feature, and the one sub-test that cannot
# be staged with a tamper. Corruption applied from outside is overwritten by
# the repair's full recopy, which is precisely the recopy's job -- so the second
# verify passes and 14d is what you get instead. Reaching this branch needs a
# fault that fires again on the recopy, from inside the process, which is what
# -test=corrupt-after-commit is: it writes over the replica AFTER the copy has been
# committed and confirmed, on every run, incremental or full.
#
# So this run does the whole ladder with both rungs failing: copy, corrupt,
# verify fails, record; full recopy, corrupt again, verify fails again, give up.
verify_failure_gives_up_subtest() {
	log "--- 14e verify-failure/gives-up: a repair that also fails verification must stop, not retry ---"

	bench_sync verify-failure gives-up -test=corrupt-after-commit -verify=fast -verify-failure-reinit
	local state failures=0 details=""

	if [ "$RUN_RC" = 0 ]; then
		failures=$((failures + 1))
		details="the run SUCCEEDED although every verify under -test=corrupt-after-commit finds a genuine difference -- either the fault did not fire or the mismatch was not treated as one"
	fi
	# The distinctive marker of the give-up branch. Without it the run may have
	# failed in the "repair could not be completed" branch instead, which is a
	# different outcome: that one blames the mechanism, this one concludes the
	# data is wrong twice over.
	if ! grep -q 'FAILED verification AGAIN after a full recopy' "$RUN_LOG" 2>/dev/null; then
		failures=$((failures + 1))
		details="${details}${details:+; }the run did not reach the give-up branch -- it failed for some other reason, so the 'do not try a third time' decision is untested"
	fi
	if ! grep -q 'will not try a third time' "$RUN_LOG" 2>/dev/null; then
		failures=$((failures + 1))
		details="${details}${details:+; }nothing said the ladder had stopped, so an operator reading this log has no way to know a third attempt is not coming"
	fi
	# And the state a human has to find afterwards.
	state="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" verify_state)"
	if [ "$state" != failed ]; then
		failures=$((failures + 1))
		details="${details}${details:+; }the replica failed verification twice but carries verify_state='$state' -- nothing will refuse the next sync into it, and a promotion will see it as clean"
	fi

	if [ "$failures" = 0 ]; then
		log "   PASS: the repair's verify failed too, vmsync stopped after one attempt, and the replica is recorded faulty"
		results_row "$CSV" verify-failure gives-up-result 0 "" "" "" "" "" "PASS gave up after one repair, replica left faulty"
	else
		warn "FAIL: $details. See $RUN_LOG"
		results_row "$CSV" verify-failure gives-up-result 1 "" "" "" "" "" "FAIL $failures check(s) failed"
	fi
}

# 14f: while the record stands, a PROMOTION must be refused as well.
#
# The assertion the other five exist to make possible. 14b and 14c prove the
# SYNC gate acts on the record; this is the only one that proves the PROMOTION
# gate does -- a separate check, in a separate package, reached by a code path
# no other sub-test crosses. That separation is exactly why the promotion gate
# could sit there passing its own unit tests, against inputs built by hand,
# while production promoted the bad replica anyway. A promotion is where a replica stops being a
# copy and becomes what users are talking to, so a replica a comparison has
# already found different from its source is precisely the one that must not
# become production without somebody saying, in a flag and in the log, that
# they are booting a copy known to be wrong.
#
# Worth asserting rather than assuming, because the check it exercises is split
# across two packages: pkg/failover decides from a struct, and the promote
# command has to fill that struct in from the domain. A promote that never
# reads verify_state off the target leaves the refusal as dead code that every
# unit test still passes -- those tests set the field by hand -- while
# production promotes the bad replica without a word. Nothing else in this
# harness would catch that: stage 6 promotes a replica it synced moments
# earlier, which carries no finding for a promotion to ignore.
#
# Placement is load-bearing and is why this runs last. 14d CLEARS the record as
# soon as a verify passes, which is the whole point of that sub-test, so a
# promotion attempted after it would meet a clean replica and "pass" by
# refusing nothing -- the same vacuous pass the stage header warns about for
# 14b and 14c. 14e then leaves a FRESH verify_state=failed behind on purpose,
# because it is the sub-test that ends with the replica faulty for a human to
# find, and that human's next move is the one being tested here.
#
# The precondition is therefore READ rather than assumed. 14e can fail or be
# skipped -- it needs a vmsync built with -test=corrupt-after-commit -- and a
# promotion refused against a replica carrying no finding at all would prove
# nothing while reporting a pass, which is worse than reporting nothing.
verify_failure_refuses_promote_subtest() {
	log "--- 14f verify-failure/refuses-promote: a promotion must be refused while the record stands ---"

	# -promote acts on the host it runs on and refuses a remote libvirt URI by
	# design -- that is what keeps a failover working when the other site is
	# unreachable -- so it needs vmsync ON the target host, exactly as stages
	# 6, 7 and 11 do. Saying so beats letting the attempt fail: a promote that
	# could not be run at all exits non-zero just like a promote that was
	# refused, and that is the confusion this whole sub-test is written to
	# avoid.
	if [ -z "${TARGET_VMSYNC_BIN:-}" ]; then
		warn "SKIP 14f: TARGET_VMSYNC_BIN is not set in $CONF, and -promote must run ON $TARGET_HOST because it refuses a remote libvirt URI by design -- so there is no way from here to attempt the promotion this sub-test is about."
		results_row "$CSV" verify-failure refuse-promote-result "" "" "" "" "" "" "SKIP TARGET_VMSYNC_BIN unset"
		return 0
	fi

	local state
	state="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" verify_state)"
	if [ "$state" != failed ]; then
		warn "SKIP 14f: $TARGET_DOMAIN carries verify_state='$state' rather than 'failed', so there is no recorded verification failure for a promotion to be refused over. 14e is what leaves one standing -- read its row above before treating this as a vmsync problem."
		results_row "$CSV" verify-failure refuse-promote-result "" "" "" "" "" "" "SKIP no verify_state record to promote against"
		return 0
	fi

	# The target host addressed by its own LOCAL uri, never TARGET_URI, for
	# the reason above.
	local local_uri="qemu:///system"
	local failures=0 details="" role role_before refuse_log refuse_rc force_log force_rc

	# Captured BEFORE the attempt so the refusal can be checked positively --
	# "the role did not change" rather than "the role is not promoted".
	# vmsync_meta_field swallows every error it meets, so a virsh that will
	# not answer, a missing xmllint or an SSH hiccup all read as an empty
	# string; an assertion phrased as [ "$role" != promoted ] is satisfied by
	# every one of those without the domain having been looked at, which is
	# the wrong-reason pass this sub-test exists to rule out. The verify_state
	# read above already proved the same path works on this pair a moment ago.
	role_before="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"

	# Both outcomes of this run are read more than once below, so they are
	# copied out of RUN_LOG/RUN_RC immediately: those two are globals that the
	# next vmsync_on_host overwrites, and an assertion reading a later run's
	# exit code while quoting this one's is exactly the kind of wrong-reason
	# pass this sub-test exists to rule out.
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" verify-failure refuse-promote \
		-promote -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN" \
		-promote-mode forced -promoted-by bench-harness
	refuse_log="$RUN_LOG"
	refuse_rc="$RUN_RC"
	if [ "$refuse_rc" = 0 ]; then
		failures=$((failures + 1))
		details="-promote SUCCEEDED against a replica recorded as having failed verification, so a copy already proven not to match its source becomes production with nothing said and nobody asked to override anything"
	elif ! grep -q "verification found this replica's contents differing from its source" "$refuse_log" 2>/dev/null; then
		# Not satisfied by the exit code alone, and deliberately so. A promote
		# that never ran -- wrong path, unreadable domain, a libvirt that would
		# not answer -- exits non-zero too, and so does one refused over some
		# unrelated piece of missing evidence. Accepting any of those as proof
		# would record this interlock as working on a run where it was never
		# consulted, which is the exact failure mode that let the gap this
		# sub-test covers survive a green harness.
		failures=$((failures + 1))
		details="-promote failed (exit=$refuse_rc) but its log never names the recorded verification failure, so something else stopped it -- a binary that is not there, a domain that could not be read, or an unrelated evidence problem all end this way, and none of them proves the finding was so much as read"
	fi

	# Refused has to mean nothing was written, not merely that something was
	# reported. A domain left promoted by a run that called itself refused is
	# worse than either outcome alone: the replica is serving and the only
	# record of how it got there says it was not allowed to.
	role="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"
	if [ "$role" != "$role_before" ]; then
		failures=$((failures + 1))
		details="${details}${details:+; }the promotion reported itself refused but $TARGET_DOMAIN's replication_role moved from '$role_before' to '$role', so the refusal is cosmetic -- and at 'promoted' every sync into this domain is now refused as well"
	fi

	# And the way past, which must exist and must be loud. An interlock with
	# no supported override is one an operator routes around by hand during
	# an outage, and an override that says nothing leaves no durable trace
	# that a copy known to be wrong was chosen deliberately -- which is the
	# only thing that distinguishes a considered decision from a mistake when
	# somebody reads this domain's metadata a week later.
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" verify-failure force-promote \
		-promote -force-promote -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN" \
		-promote-mode forced -promoted-by bench-harness
	force_log="$RUN_LOG"
	force_rc="$RUN_RC"
	# Armed the moment the promotion may have taken, so the stage's EXIT trap
	# can put the role back if anything between here and the restore below
	# ends the run instead -- a die, a Ctrl+C, a failed assertion that exits.
	[ "$force_rc" = 0 ] && VF_PROMOTED=yes
	if [ "$force_rc" != 0 ]; then
		failures=$((failures + 1))
		details="${details}${details:+; }-force-promote failed too (exit=$force_rc), so the documented way past this refusal does not work and an operator facing a real outage has no supported way to boot the only copy they have left"
	elif ! grep -q 'promoted despite' "$force_log" 2>/dev/null; then
		failures=$((failures + 1))
		details="${details}${details:+; }-force-promote succeeded without recording WHAT it was overriding, so the override is indistinguishable in the log from an ordinary promotion of a healthy replica"
	elif ! grep -q "verification found this replica's contents differing from its source" "$force_log" 2>/dev/null; then
		failures=$((failures + 1))
		details="${details}${details:+; }-force-promote said it promoted despite something, but never that the something was the recorded verification failure -- so the finding was still not read, and the override is loud about the wrong thing"
	fi

	role="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"
	if [ "$force_rc" = 0 ] && [ "$role" != promoted ]; then
		failures=$((failures + 1))
		details="${details}${details:+; }-force-promote exited 0 but left replication_role='$role', so it reported a promotion it did not actually perform"
	fi

	# Whatever any of the above found, put the role back -- unconditionally,
	# and not behind any of the branches, because the assertions are the part
	# most likely to be wrong and the restore is the part that must not be.
	# The stage's RETURN trap heals this replica with a -force-clean sync, and
	# a sync into a promoted domain is refused by the role gate -- so a target
	# left promoted here does not merely fail this sub-test, it turns the heal
	# into a die() that ends the whole run with a knowingly corrupted replica
	# still in place. -update-role=target is the same documented way back
	# stage 6 uses, and it takes the promotion record with it.
	retarget_promoted_target verify-failure restore-role "$local_uri"
	role="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"
	if [ "$role" = target ]; then
		# Verified back, so the stage's EXIT trap has nothing left to undo.
		VF_PROMOTED=no
	else
		failures=$((failures + 1))
		details="${details}${details:+; }the way back did not take and $TARGET_DOMAIN is left with replication_role='$role' rather than 'target'"
		# Only a role that still REFUSES syncs is an emergency, and only that
		# one deserves the full remedy printed: the heal on the way out of this
		# stage is the very next thing that would run into it.
		case "$role" in
		promoted | source | paused) warn_target_still_promoted "$role" ;;
		esac
	fi

	if [ "$failures" = 0 ]; then
		log "   PASS: the promotion was refused by name, the domain stayed a target, and the override promoted it while saying what it overrode"
		results_row "$CSV" verify-failure refuse-promote-result 0 "" "" "" "" "" "PASS promotion refused while the finding stands"
	else
		warn "FAIL: $details. See $refuse_log and $force_log"
		results_row "$CSV" verify-failure refuse-promote-result 1 "" "" "" "" "" "FAIL $failures check(s) failed"
	fi
}

stage_wedge() {
	log "=== Stage 12: a failed run must not wedge the next one ==="

	if [ "$DRY_RUN" = yes ]; then
		bench_sync wedge baseline -reinit
		bench_sync wedge failing-run "-test=failure-define"
		bench_sync wedge recovery
		results_row "$CSV" wedge result DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	stage_needs_target_shutoff "$CSV" wedge "stage wedge" || return 0

	# The failing run has to WRITE, or there is no advanced mtime and nothing
	# to wedge: an incremental with a clean dirty bitmap returns before it
	# touches the base. So the guest must dirty its own disk first, which
	# needs a running source with a usable agent -- the same requirement, and
	# the same skip, as stage verify-long.
	local src_state
	src_state="$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN")" || src_state="unknown"
	if [ "$src_state" != running ]; then
		warn "SKIP stage wedge: source domain '$SOURCE_DOMAIN' is '$src_state', but the failing run has to copy something for there to be a wedge to test"
		results_row "$CSV" wedge precondition "" "" "" "" "" "" "SKIP source domain not running"
		return 0
	fi
	# Waited for, not merely probed. Any earlier stage in the list may have
	# restarted the source -- stage 11's invert_cleanup does exactly that --
	# and an agent still finishing its boot turns this stage's one real
	# assertion into a SKIP whose message blames the guest's configuration.
	# Stages 8, 10, 13, 15 and 16 carry the same line.
	#
	# BARE, with no GUEST_DIRTY guard, unlike the other five: this stage has
	# no fallback. guest_exec_available here and guest_dirty below are both
	# unconditional, because a failing run that writes nothing leaves the
	# mtime untouched and there is no wedge left to test. The guest is a hard
	# requirement, so the wait is unconditional too.
	#
	# `|| true` deliberately: on timeout fall through to
	# guest_exec_available, because it is the one that says WHICH of the two
	# problems this is -- no agent answering at all, or an agent that answers
	# but blocks guest-exec. Returning early here would swallow that.
	wait_for_guest_agent || true
	if ! guest_exec_available; then
		warn "SKIP stage wedge: $GUEST_EXEC_WHY -- without guest writes the failing run copies nothing, leaves the mtime untouched, and this stage would report a green result having tested nothing"
		results_row "$CSV" wedge precondition "" "" "" "" "" "" "SKIP guest-exec unavailable"
		return 0
	fi

	# Baseline, so the pair is clean and the target carries a
	# last_sync_timestamp for the failing run to leave behind.
	bench_sync wedge baseline -reinit
	if [ "$RUN_RC" != 0 ]; then
		warn "baseline full sync for the wedge test failed (see $RUN_LOG) -- aborting stage 12$(bench_sync_hint)"
		return 1
	fi

	local sync_before
	sync_before="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_sync_timestamp)"
	if [ -z "$sync_before" ]; then
		warn "the target carries no last_sync_timestamp after a successful baseline -- something is wrong upstream of this stage"
		results_row "$CSV" wedge precondition 1 "" "" "" "" "" "FAIL no last_sync_timestamp after baseline"
		return 1
	fi
	log "--- last_sync_timestamp after baseline: $sync_before ---"

	guest_dirty || {
		warn "could not dirty the source guest's disk -- the failing run below would copy nothing, so this stage would prove nothing"
		results_row "$CSV" wedge precondition "" "" "" "" "" "" "SKIP guest_dirty failed"
		return 0
	}

	# The failing run: copies, commits, then fails on the redefine.
	log "--- running a sync that copies successfully and then fails (expect: non-zero exit) ---"
	bench_sync wedge failing-run "-test=failure-define"
	if [ "$RUN_RC" = 0 ]; then
		warn "FAIL: -test=failure-define exited 0 -- the fault did not fire, so nothing below is testing a failed run"
		results_row "$CSV" wedge failing-run 1 "" "" "" "" "" "FAIL fault injection did not fail the run"
		return 1
	fi

	# What the failed run must and must not have left behind.
	local sync_after written_at w_ok=1 s_ok=1
	sync_after="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_sync_timestamp)"
	written_at="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replica_written_at)"

	[ -n "$written_at" ] && w_ok=0
	if [ "$w_ok" = 0 ]; then
		log "   PASS: the failed run recorded replica_written_at='$written_at'"
		results_row "$CSV" wedge written-at 0 "" "" "" "" "" "PASS replica_written_at recorded by a failed run"
	else
		warn "FAIL: the failed run recorded no replica_written_at, so the next run has nothing but the stale last_sync_timestamp to compare against -- the wedge is still there. See $RUN_LOG"
		results_row "$CSV" wedge written-at 1 "" "" "" "" "" "FAIL no replica_written_at after a failed run"
	fi

	# It must NOT have advanced: last_sync_timestamp means "a run completed",
	# and this one did not. Advancing it would turn a replication stall into a
	# replica that failover believes is good.
	[ "$sync_after" = "$sync_before" ] && s_ok=0
	if [ "$s_ok" = 0 ]; then
		log "   PASS: last_sync_timestamp still '$sync_after' -- unchanged by the failed run"
		results_row "$CSV" wedge last-sync-held 0 "" "" "" "" "" "PASS last_sync_timestamp not advanced by a failed run"
	else
		warn "FAIL: last_sync_timestamp moved from '$sync_before' to '$sync_after' on a run that FAILED -- failover reads that field as evidence a sync landed, so this replica now looks promotable when it is not"
		results_row "$CSV" wedge last-sync-held 1 "" "" "" "" "" "FAIL last_sync_timestamp advanced by a failed run"
	fi

	# The actual regression: the NEXT run must not be refused.
	log "--- running again (expect: not refused by the out-of-band-write check) ---"
	bench_sync wedge recovery
	if grep -q "newer than the last sync timestamp" "$RUN_LOG" 2>/dev/null; then
		warn "FAIL: the run after a failed one was REFUSED by the out-of-band-write check -- this is the wedge, unfixed. See $RUN_LOG"
		results_row "$CSV" wedge recovery 1 "" "" "" "" "" "FAIL next run refused after a failed run"
		return 1
	fi
	if [ "$RUN_RC" != 0 ]; then
		# Refusal is what this stage is about; any OTHER failure is still a
		# failure, but naming it separately keeps the report honest about
		# which thing broke.
		warn "the run after a failed one did not succeed, though it was NOT refused by the mtime check (see $RUN_LOG)$(bench_sync_hint)"
		results_row "$CSV" wedge recovery 1 "" "" "" "" "" "FAIL next run failed for some other reason"
		return 1
	fi
	log "   PASS: the run after a failed one was not refused"
	results_row "$CSV" wedge recovery 0 "" "" "" "" "" "PASS next run not refused"

	if [ "$w_ok" != 0 ] || [ "$s_ok" != 0 ]; then
		return 1
	fi
	return 0
}
# --- Stage 11: -invert (reversing a pair's direction) ------------------------
#
# Nothing benched inversion before this, which is why it earns a stage: it is
# the one operation that rewrites BOTH ends' metadata, and every one of its
# failure modes leaves a pair that looks configured and cannot sync.
#
# The check the stage was written for is the disk-path one. -target-disk-path
# names where THIS direction's replicas go, so after an inversion the same
# value points at where the new SOURCE keeps its disks, not the new target. Reuse
# it on the reversed sync and the copy lands somewhere the new target does not
# keep its disks; the domain is then redefined to match and its original disks
# are orphaned -- still on disk, still costing space, referenced by nothing.
# vmsync's answer is to warn and name the value to use, so that warning is
# asserted here: that it fires when the two ends differ, and that it names the
# right directory.
#
# What this stage deliberately does NOT do is run the reversed sync. That would
# write into the SOURCE domain's disks, which no other stage does and which the
# harness's own warnings about Stage 4 exist for -- and it would prove only what
# the assertions below already establish. Everything here is metadata and log
# text; the source's disks are never written.
stage_invert() {
	log "=== Stage 11: -invert direction reversal ==="
	local sc=invert
	local fo_ok=0

	if [ -z "${TARGET_VMSYNC_BIN:-}" ]; then
		warn "TARGET_VMSYNC_BIN is not set in $CONF -- skipping stage 11. An inversion needs the target promoted first, and -promote must run ON the target host (it refuses a remote libvirt URI by design)."
		results_row "$CSV" "$sc" skipped 0 "" "" "" "" "" "SKIPPED TARGET_VMSYNC_BIN unset"
		return 0
	fi

	if [ "$DRY_RUN" = yes ]; then
		bench_sync "$sc" baseline -reinit
		fo_check "$sc" "invert flips both ends' roles" 0
		fo_check "$sc" "the old direction is refused afterwards" 0
		fo_check "$sc" "invert is idempotent" 0
		return 0
	fi

	stage_needs_target_shutoff "$CSV" "$sc" "stage invert" || return 0
	reset_pair_state "$sc" yes
	require_target_syncable "$sc" || return 0

	# The backstop. An inversion leaves the SOURCE marked as a replication
	# target, and a source in that state refuses to be synced FROM by every
	# later stage and every scheduled run in the estate -- a worse thing to
	# leave behind than a promoted target, because nothing else in this
	# harness resets the source. An EXIT trap rather than RETURN for the
	# reason Stage 6 gives: RETURN does not fire on a signal.
	INVERT_DONE=no
	INVERT_CLEANED=no
	INVERT_STOPPED_SOURCE=no
	invert_cleanup() {
		[ "$INVERT_CLEANED" = yes ] && return 0
		INVERT_CLEANED=yes

		# The source restart comes FIRST and is unconditional on
		# INVERT_DONE: this stage shuts the source down to satisfy
		# -invert's own precondition, and leaving a production-shaped
		# source powered off is a worse thing to walk away from than any
		# metadata this stage could scramble. It also has to happen even
		# when the stage aborted before inverting anything.
		if [ "$INVERT_STOPPED_SOURCE" = yes ]; then
			local now_state
			now_state="$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)"
			if [ "$now_state" != running ]; then
				log "   starting the source domain again (this stage shut it down)"
				virsh_uri "$SOURCE_URI" start "$SOURCE_DOMAIN" >/dev/null 2>&1 \
					|| warn "could not start '$SOURCE_DOMAIN' again -- start it by hand; every later stage that dirties the guest needs it running"
			fi
		fi

		[ "$INVERT_DONE" = yes ] || return 0
		log "stage 11: putting the pair back the way round it started"
		# virsh, not vmsync -update-role: this has to work when the code
		# under test is what is broken. reset_pair_state explains at length.
		reset_pair_state "$sc" yes
		bench_sync "$sc" heal -reinit
		if [ "$RUN_RC" != 0 ]; then
			warn "stage 11: the healing -reinit did not succeed (see $RUN_LOG). $SOURCE_DOMAIN and $TARGET_DOMAIN have had their vmsync metadata cleared, so nothing refuses a sync -- but the pair has no checkpoint chain until one completes."
		fi
	}
	trap invert_cleanup EXIT

	# --- baseline ------------------------------------------------------------
	bench_sync "$sc" baseline -reinit
	if [ "$RUN_RC" != 0 ]; then
		warn "baseline full sync failed (see $RUN_LOG) -- aborting stage 11 before anything is inverted$(bench_sync_hint)"
		invert_cleanup
		trap - EXIT
		return 1
	fi

	# Captured BEFORE the inversion: afterwards the roles are swapped and
	# "which end keeps its disks where" reads backwards.
	local new_target_dir new_source_dir cpts_before
	new_target_dir="$(domain_disk_dir "$SOURCE_URI" "$SOURCE_DOMAIN")"
	new_source_dir="$(domain_disk_dir "$TARGET_URI" "$TARGET_DOMAIN")"
	cpts_before="$(vmsync_checkpoint_count "$SOURCE_URI" "$SOURCE_DOMAIN")"

	# The two ends as VMSYNC spells them, read from what the baseline sync
	# just wrote, never rebuilt from SOURCE_HOST/TARGET_HOST.
	#
	# Stage 6 makes the same choice and gives the reason: a reference this
	# harness reconstructs would be asserting that two strings this harness
	# built match each other. These are the real ones, and comparing them
	# also catches the regression that once wrote replica_source as
	# "127.0.0.1:<vm>" -- a name for every machine and therefore for none.
	local src_ref tgt_ref
	src_ref="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replica_source)"
	tgt_ref="$(vmsync_meta_field "$SOURCE_URI" "$SOURCE_DOMAIN" replica_targets)"
	case "$tgt_ref" in
	*,*)
		# A source that fans out to several targets. The entry for THIS pair
		# cannot be picked apart from the others without reconstructing a
		# hostname, which is the thing being avoided.
		warn "$SOURCE_DOMAIN replicates to more than one target ($tgt_ref); the peer-reference assertions need a single-target pair"
		tgt_ref=""
		;;
	esac
	log "disk directories: new source (currently target) = ${new_source_dir:-<scattered>}, new target (currently source) = ${new_target_dir:-<scattered>}"

	if [ "${cpts_before:-0}" -gt 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the baseline left a checkpoint chain on the source" "$fo_ok" \
		"$SOURCE_DOMAIN has $cpts_before vmsync checkpoints, so there is no chain for the inversion to discard and that assertion below would pass vacuously"

	# --- promote, so there is something to invert toward ---------------------
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" promote \
		-promote -target-uri "qemu:///system" -target-domain "$TARGET_DOMAIN" \
		-promote-mode planned -promoted-by bench-harness
	if [ "$RUN_RC" != 0 ]; then
		warn "promote failed (see $RUN_LOG) -- aborting stage 11; an inversion needs a promoted peer"
		# The promotion may have landed even though the command failed, so
		# the reset has to run -- and run NOW rather than at shell exit,
		# which is where an armed EXIT trap would fire. A target left
		# promoted refuses every sync in the estate, so every later stage
		# would fail for a reason that has nothing to do with them.
		INVERT_DONE=yes
		invert_cleanup
		trap - EXIT
		return 1
	fi
	INVERT_DONE=yes

	# --- the guard: inversion is refused while the old source runs -----------
	# An inversion makes the old source a replication target, and a running
	# target is one scheduled sync away from being overwritten under a live
	# workload. vmsync refuses rather than stopping a production VM as a side
	# effect of a metadata command -- which is exactly the kind of helpfulness
	# nobody wants from a tool that can also delete disks.
	#
	# Free to assert, because the source IS running at this point: every other
	# stage needs it up.
	local src_state
	src_state="$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)"
	if [ "$src_state" = running ]; then
		vmsync_verb_pair "$sc" invert-while-running -invert
		if [ "$RUN_RC" != 0 ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "invert is refused while the old source is still running" "$fo_ok" \
			"exit $RUN_RC -- inverting would make $SOURCE_DOMAIN a replication target while it is serving, and the next sync would overwrite it under a live workload. See $RUN_LOG"

		if grep -qi "shut it down" "$RUN_LOG" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "and says what to do about it" "$fo_ok" \
			"the refusal in $RUN_LOG does not tell the operator to shut the domain down first"
	else
		warn "SKIP the running-source refusal check: $SOURCE_DOMAIN is '$src_state', not running"
		results_row "$CSV" "$sc" invert_refuses_running_source "" "" "" "" "" "" "SKIP source not running"
	fi

	# --- stop the source, which is that precondition -------------------------
	if [ "$src_state" = running ]; then
		log "   shutting the source down: -invert requires it, because the inversion makes it a replication target"
		INVERT_STOPPED_SOURCE=yes
		local now_state="$src_state"
		if graceful_shutdown "$SOURCE_URI" "$SOURCE_DOMAIN" \
			"$SOURCE_SHUTDOWN_WAIT_SECONDS" "the source"; then
			now_state=shutoff
		fi
		local waited="$SHUTDOWN_WAITED"
		if [ "$now_state" != shutoff ]; then
			# Deliberately NOT destroyed. Stage 6 will hard-stop a disposable
			# replica, but this is the SOURCE -- the one domain in this pair
			# standing in for production -- and pulling its power to run a
			# test is a worse trade than not running the test. The cleanup
			# still starts it if it did stop later.
			warn "SKIP the rest of stage 11: $SOURCE_DOMAIN did not shut down within ${waited}s and this stage will not destroy the source to proceed. Raise SOURCE_SHUTDOWN_WAIT_SECONDS if this guest is legitimately slow to stop."
			results_row "$CSV" "$sc" invert_precondition "" "" "" "" "" "" "SKIP source would not shut down"
			invert_cleanup
			trap - EXIT
			return 0
		fi
	fi

	# --- invert ---------------------------------------------------------------
	# Run from here rather than on either host: -invert genuinely spans both
	# ends, and this is the one failover verb that takes a remote URI.
	vmsync_verb_pair "$sc" invert -invert
	if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "invert succeeds against a promoted peer" "$fo_ok" "exit $RUN_RC -- $(log_reason "$RUN_LOG")"

	# --- both ends' metadata flipped -----------------------------------------
	local got
	got="$(vmsync_meta_field "$SOURCE_URI" "$SOURCE_DOMAIN" replication_role)"
	if [ "$got" = target ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the old source is now a replication target" "$fo_ok" \
		"$SOURCE_DOMAIN's replication_role is '$got', not 'target'"

	got="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"
	if [ "$got" = source ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the promoted replica is now the source" "$fo_ok" \
		"$TARGET_DOMAIN's replication_role is '$got', not 'source'"

	if [ -n "$tgt_ref" ]; then
		got="$(vmsync_meta_field "$SOURCE_URI" "$SOURCE_DOMAIN" replica_source)"
		if [ "$got" = "$tgt_ref" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the new target records who it now replicates from" "$fo_ok" \
			"replica_source is '$got', expected '$tgt_ref' -- the same string the baseline sync wrote as this source's replica_target"
	else
		results_row "$CSV" "$sc" new_target_replica_source "" "" "" "" "" "" "SKIP the pair fans out to several targets"
	fi

	if [ -n "$src_ref" ]; then
		got="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replica_targets)"
		case ",$got," in
		*",$src_ref,"*) fo_ok=0 ;;
		*) fo_ok=1 ;;
		esac
		fo_check "$sc" "the new source records who it now replicates to" "$fo_ok" \
			"replica_targets is '$got', which does not contain '$src_ref' -- the same string the baseline sync wrote as this target's replica_source"
	else
		results_row "$CSV" "$sc" new_source_replica_targets "" "" "" "" "" "" "SKIP the baseline recorded no replica_source to compare against"
	fi

	# The promotion record goes with the promotion. Leaving it would make a
	# domain that is now an ordinary source still read as failed-over-to.
	got="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" promoted_at)"
	if [ -z "$got" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the promotion record is cleared by the inversion" "$fo_ok" \
		"promoted_at is still '$got' on a domain that is now simply the source"

	# --- the old source's checkpoint chain is discarded ----------------------
	# It describes a chain running the other way, a later fail-back would
	# chain onto it, and it blocks the undefine that every sync INTO this
	# domain now ends with.
	local cpts_after
	cpts_after="$(vmsync_checkpoint_count "$SOURCE_URI" "$SOURCE_DOMAIN")"
	if [ "${cpts_after:-1}" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the old source's checkpoint chain is discarded" "$fo_ok" \
		"$SOURCE_DOMAIN still has $cpts_after vmsync checkpoints after the inversion; a fail-back would chain onto a chain running the wrong way"

	# --- the warnings an operator has to act on ------------------------------
	if grep -q "must be a full one" "$RUN_LOG" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "invert says the first reversed sync must be full" "$fo_ok" \
		"no such warning in $RUN_LOG -- there is no checkpoint chain this way round, and an operator not told that will try an incremental"

	# THE check this stage exists for.
	if [ -z "$new_target_dir" ] || [ -z "$new_source_dir" ]; then
		warn "SKIP the -target-disk-path warning check: one of the domains keeps its disks in more than one directory, which is the case vmsync deliberately says nothing about"
		results_row "$CSV" "$sc" disk_path_warning "" "" "" "" "" "" "SKIP disks span several directories"
	elif [ "$new_target_dir" = "$new_source_dir" ]; then
		# Symmetric layout: leaving -target-disk-path unset already puts the
		# copy at the source's own path, so a warning would be noise. Assert
		# the SILENCE -- a warning that always fires teaches operators to
		# ignore it.
		if grep -q "different directories" "$RUN_LOG" 2>/dev/null; then fo_ok=1; else fo_ok=0; fi
		fo_check "$sc" "no disk-path warning when both ends use the same directory" "$fo_ok" \
			"invert warned about differing directories when both ends use $new_source_dir"
	else
		if grep -q "different directories" "$RUN_LOG" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "invert warns that the reversed sync needs a different -target-disk-path" "$fo_ok" \
			"the two ends keep disks in different directories ($new_source_dir vs $new_target_dir) and nothing in $RUN_LOG said so -- reusing the old value would orphan $SOURCE_DOMAIN's disks"

		if grep -q -- "-target-disk-path $new_target_dir" "$RUN_LOG" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the warning names the directory to use" "$fo_ok" \
			"the warning does not name '$new_target_dir', which is where $SOURCE_DOMAIN actually keeps its disks -- a warning an operator cannot act on is not one"
	fi

	# --- the interlock: the OLD direction is now refused ---------------------
	# The half that makes an interrupted inversion survivable. Syncing the
	# old way round would overwrite the new source with its own replica, and
	# the role gate is what stands between a cron job and exactly that.
	#
	# Nothing is written by this: the gate runs immediately after the target
	# connection, long before -reinit's disk removal or any copy.
	bench_sync "$sc" old-direction
	if [ "$RUN_RC" != 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "a sync in the old direction is refused after inverting" "$fo_ok" \
		"a sync exited 0 into $TARGET_DOMAIN, which is now the SOURCE of this pair -- it would overwrite the original with its own replica. See $RUN_LOG"

	# --- idempotence ---------------------------------------------------------
	# An inversion is two metadata writes on two hosts, so the second can
	# fail with the first done. Re-running is the documented recovery, and it
	# has to be safe on a pair that is already fully inverted.
	vmsync_verb_pair "$sc" invert-again -invert
	if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "inverting an already-inverted pair succeeds" "$fo_ok" \
		"exit $RUN_RC -- re-running is the recovery for a half-applied inversion, so it must not fail on a complete one: $(log_reason "$RUN_LOG")"

	if grep -qi "already inverted" "$RUN_LOG" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "and says it had nothing to do" "$fo_ok" \
		"no 'already inverted' in $RUN_LOG -- a second run reporting success without saying it was a no-op reads as having done the work twice"

	invert_cleanup
	trap - EXIT
	return 0
}

# log_reason FILE -- the line from a vmsync log most likely to say why it
# failed, for putting in an assertion's failure detail.
#
# Worth the few lines. "see <path>" is a fine pointer when somebody is sitting
# at the machine, and useless in a pasted report -- which is how these results
# actually get read. A stage that fails without quoting the reason costs a
# whole extra run to diagnose.
#
# Prefers the last ERROR/FATAL line, since vmsync's trace output ends with its
# own summary lines after the real cause; falls back to the last non-empty
# line. Newlines and commas are squashed because this lands in a CSV field.
log_reason() {
	local f="$1" line=""
	[ -f "$f" ] || { printf 'no log at %s' "$f"; return 0; }
	line="$(grep -iE 'ERROR|FATAL' "$f" 2>/dev/null | tail -1)"
	[ -z "$line" ] && line="$(grep -v '^[[:space:]]*$' "$f" 2>/dev/null | tail -1)"
	printf '%s' "$line" | tr '\n' ' ' | tr ',' ';' | cut -c1-400
}

# vmsync_verb_pair SCENARIO PHASE ARGS... -- run a vmsync verb that spans BOTH
# ends, from here.
#
# -invert is the only one: it writes to the old source and the promoted
# replica, so unlike -promote it cannot run on one host with a local URI.
# Distinct from run_vmsync, which adds a prometheus textfile and the transport
# flags a sync needs and a verb rejects.
vmsync_verb_pair() {
	local scenario="$1" phase="$2"
	shift 2
	local log_file="$RUN_DIR/logs/${scenario}.${phase}.log"
	RUN_LOG="$log_file"
	local args=(
		-source-uri "$SOURCE_URI" -source-domain "$SOURCE_DOMAIN"
		-target-uri "$TARGET_URI" -target-domain "$TARGET_DOMAIN"
	)
	[ -n "${SSH_USER:-}" ] && args+=(-ssh-user "$SSH_USER")
	[ -n "${SSH_KEY:-}" ] && args+=(-ssh-key "$SSH_KEY")
	[ -n "${SSH_PORT:-}" ] && args+=(-ssh-port "$SSH_PORT")
	[ -n "${SSH_KNOWN_HOSTS:-}" ] && args+=(-ssh-known-hosts "$SSH_KNOWN_HOSTS")
	args+=("$@")
	log "-> $scenario/$phase"
	log "   $VMSYNC_BIN ${args[*]}"
	set +e
	"$VMSYNC_BIN" "${args[@]}" >"$log_file" 2>&1
	RUN_RC=$?
	set -e
	return 0
}

# domain_disk_dir URI DOMAIN -> the single directory this domain keeps its
# disks in, or empty when they are spread across more than one.
#
# Empty rather than a first answer on purpose: it mirrors vmsync's own
# singleDiskDir, which says nothing at all about a scattered domain because
# there is no single -target-disk-path that could describe one.
# domblklist rather than xmllint on the domain XML, unlike disk_source_path
# beside it: --xpath on an attribute returns nodes as `file="..." file="..."`
# on one line, which only splits back apart correctly if no path contains a
# space. virsh prints one disk per row and already has to be installed.
#
# $2 == "disk" drops cdroms and floppies, which have source paths and are not
# what a replica is made of.
domain_disk_dir() {
	virsh_uri "$1" domblklist "$2" --details 2>/dev/null \
		| awk '$2 == "disk" && $4 ~ /^\// { p = $4; sub(/\/[^\/]*$/, "", p); print p }' \
		| sort -u \
		| awk 'NR==1 { d=$0 } NR>1 { exit 1 } END { if (NR==1) print d }'
}

# domain_disk_devs URI DOMAIN -> every disk target dev, one per line.
#
# Every DISK, not just the qcow2 ones source_qcow_devs reports: this exists to
# enumerate what an external snapshot would touch if not told otherwise, and
# libvirt will happily put a qcow2 overlay over a raw disk as well. Narrowing
# it to qcow2 would leave exactly the disks that need excluding un-excluded.
#
# domblklist over xmllint for the reason domain_disk_dir gives beside it, and
# $2 == "disk" to drop cdroms and floppies, which have no chain worth touching.
domain_disk_devs() {
	virsh_uri "$1" domblklist "$2" --details 2>/dev/null \
		| awk '$2 == "disk" && $3 != "" { print $3 }'
}

# vmsync_checkpoint_count URI DOMAIN -> how many vmsync-managed checkpoints
# the domain carries.
#
# Only vmsync's own: a domain may legitimately carry checkpoints somebody
# else created, and counting those would make "the chain was discarded" fail
# for a reason that has nothing to do with vmsync.
vmsync_checkpoint_count() {
	virsh_uri "$1" checkpoint-list "$2" --name 2>/dev/null \
		| grep -c '^vmsync-cpt-' || true
}
vmsync_verb() {
	local scenario="$1" phase="$2"
	shift 2
	local log_file="$RUN_DIR/logs/${scenario}.${phase}.log"
	RUN_LOG="$log_file"
	# -target-domain is passed even though the two read-only verbs this
	# started out serving (-list-restore-points, -clone-restore-point) work
	# off the filesystem alone and ignore it. -restore-restore-point and
	# -update-role do not: both act on the domain, and both refuse without
	# it. Leaving it out made every verb that touches libvirt fail here for a
	# reason that had nothing to do with what was being tested.
	local args=(-target-uri "$TARGET_URI" -target-domain "$TARGET_DOMAIN")
	# VERB_OMIT_DISK_PATH=yes leaves -target-disk-path off, which is how the
	# restore's ability to find its own restore points gets tested: it reads
	# the directory off the target domain, and the flag would mask a failure
	# to do so.
	[ "${VERB_OMIT_DISK_PATH:-no}" = yes ] || args+=(-target-disk-path "$TARGET_DISK_PATH")
	[ -n "${SSH_USER:-}" ] && args+=(-ssh-user "$SSH_USER")
	[ -n "${SSH_KEY:-}" ] && args+=(-ssh-key "$SSH_KEY")
	[ -n "${SSH_PORT:-}" ] && args+=(-ssh-port "$SSH_PORT")
	[ -n "${SSH_KNOWN_HOSTS:-}" ] && args+=(-ssh-known-hosts "$SSH_KNOWN_HOSTS")
	args+=("$@")
	log "-> $scenario/$phase"
	log "   $VMSYNC_BIN ${args[*]}"
	"$VMSYNC_BIN" "${args[@]}" >"$log_file" 2>&1
}
# source_qcow_devs -- every qcow2 disk target dev on the source domain, one
# per line, in the order libvirt reports them (which is the order vmsync
# itself iterates, so the LAST one here is the one -test=fail-last-disk
# refuses).
source_qcow_devs() {
	virsh_uri "$SOURCE_URI" dumpxml "$SOURCE_DOMAIN" 2>/dev/null \
		| xmllint --xpath "//disk[driver/@type='qcow2']/target/@dev" - 2>/dev/null \
		| tr ' ' '\n' \
		| sed -n 's/.*dev="\([^"]*\)".*/\1/p'
}

# target_base_fingerprints -- "dev mtime size blocks" for every target base
# image, one per line.
#
# mtime is the assertion that matters: qemu-img commit writes the base, so a
# disk that committed has a newer one. Size and allocated blocks ride along
# because they move too, and a fingerprint agreeing on all three is much
# harder to pass by accident than one resting on a single number.
#
# Reads the paths from the TARGET's own domain XML rather than deriving them,
# so a relocated -target-disk-path is followed rather than guessed at.
target_base_fingerprints() {
	local dev path
	while read -r dev; do
		[ -n "$dev" ] || continue
		path="$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$dev")" || true
		if [ -z "$path" ]; then
			printf '%s MISSING\n' "$dev"
			continue
		fi
		printf '%s %s\n' "$dev" \
			"$(ssh_host_cmd "$TARGET_HOST" stat -c '%Y %s %b' "$path" 2>/dev/null | tr -d '\r')"
	done < <(source_qcow_devs)
}

# target_disk_paths -> the target's own path for every qcow2 disk of the source
# domain, one per line.
#
# Read off the TARGET domain's own XML, never composed from TARGET_DISK_PATH,
# for the reason target_base_fingerprints reads it too: that XML is what the
# replica actually is. After an interrupted rebuild it is also the thing under
# test, because it still describes the copy the rebuild replaced -- which is
# exactly why every other promotion check passes.
#
# The devs are collected with mapfile before anything is run over SSH. A
# `while read` fed by a process substitution shares its stdin with every
# command in the loop body, and ssh reads stdin by default, so an ssh call
# inside such a loop can swallow the remaining disks and silently shorten the
# list this harness then asserts against.
target_disk_paths() {
	local -a devs=()
	local dev path
	mapfile -t devs < <(source_qcow_devs)
	# Guarded because "${devs[@]}" on an empty array is an unbound variable
	# under `set -u` on bash before 4.4, which would end the whole harness
	# rather than this function.
	[ "${#devs[@]}" -gt 0 ] || return 0
	for dev in "${devs[@]}"; do
		[ -n "$dev" ] || continue
		path="$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$dev")" || true
		[ -n "$path" ] && printf '%s\n' "$path"
	done
	return 0
}

# sweep_replaced_disks -- remove every .vmsync-replaced-* file beside the
# target's disks.
#
# Two call sites need it for two different reasons. Before an interruption is
# staged, because "exactly ONE aside file per disk" is the assertion and a set
# left by the baseline -reinit ten seconds earlier would fail it for a reason
# that has nothing to do with vmsync. After a stage that forced rename mode,
# because a full-size copy per disk left on the target's filesystem is how a
# long run fills it and then fails three stages later for a cause nobody
# connects back here.
sweep_replaced_disks() {
	local -a paths=()
	local path
	mapfile -t paths < <(target_disk_paths)
	[ "${#paths[@]}" -gt 0 ] || return 0
	for path in "${paths[@]}"; do
		[ -n "$path" ] || continue
		ssh_host_cmd "$TARGET_HOST" "rm -f '${path}'.vmsync-replaced-*" >/dev/null 2>&1 || true
	done
	return 0
}

# kill_orphaned_target_exports -- stop any qemu-nbd the TARGET host is still
# running for this domain, and remove its pidfile.
#
# Only stage 16 needs this, and only because of what its fault does. Every
# other failure path in vmsync stops its own exports: the deferred cleanup
# runs, or the signal handler replays the registered stop commands.
# -test=die-writing-base calls os.Exit with the write export still open, and
# that is the point of it -- nothing unwinds, exactly as nothing unwinds after
# a power cut. What it leaves behind on the target is a qemu-nbd holding a disk
# file open.
#
# It breaks none of this stage's assertions, since nothing here opens the
# replica's disks. What it does is hold that file's blocks after a later `rm`,
# so an unswept run would leak a process and a disk's worth of space per
# invocation -- and this harness is run repeatedly against the same target.
#
# The pidfile name is vmsync's own (vmsync-qemu-nbd-<target domain>-<dev>.pid
# in -target-runtime-dir, which this harness never overrides, so /run/vmsync).
# The `[ -f ]` guard is there because an unmatched glob arrives at the remote
# shell as its own literal text.
#
# The pid is VERIFIED against the process's argv before anything is signalled,
# for the reason util.VerifiedKillCommand exists: kill -9 succeeds against any
# live pid, recycled or not, so a number read out of a file proves nothing by
# itself. This pidfile is the worst case for that. It is left behind by a
# -test=die-writing-base run that calls os.Exit with nothing unwinding, so
# nobody removes it; by the time a later invocation sweeps it, the number in it
# may belong to anything the target has started since. The sweep runs as root
# on a machine that is running the bench.
#
# qemu-nbd is started with `--pid-file <this same path>`, so the path is one of
# its own argv words and an argv carrying it verbatim cannot belong to anything
# else.
#
# `${dir%/}` because the path in that argv comes from path.Join, which CLEANS
# its result: a TARGET_RUNTIME_DIR ending in a slash would make this glob
# produce `/run/vmsync//vmsync-...pid`, which is not the spelling qemu-nbd
# carries, so the check would refuse every export and sweep nothing. An
# interior double slash still would. This fails CLOSED -- the orphan is left
# running rather than a stranger killed -- and a refusal is reported rather
# than discarded, so a sweep that did nothing cannot read as a clean one.
#
# `2>/dev/null` goes BEFORE `< /proc/$q/cmdline`, not after. Redirections are
# applied left to right, so with the input redirect first the shell tries the
# open while stderr is still ours and announces "No such file or directory"
# for every pid that has already gone -- which here is the usual case.
kill_orphaned_target_exports() {
	local dir="${TARGET_RUNTIME_DIR:-/run/vmsync}"
	dir="${dir%/}"
	local refused
	refused="$(ssh_host_cmd "$TARGET_HOST" \
		"for p in ${dir}/vmsync-qemu-nbd-${TARGET_DOMAIN}-*.pid; do [ -f \"\$p\" ] || continue; q=\$(cat \"\$p\" 2>/dev/null); case \"\${q:-x}\" in *[!0-9]*) q= ;; esac; if [ -n \"\$q\" ] && tr '\\0' '\\n' 2>/dev/null < \"/proc/\$q/cmdline\" | grep -qxF \"\$p\"; then kill -9 \"\$q\" 2>/dev/null || true; else echo \"\$p (recorded pid '\$q' does not carry it in argv)\"; fi; rm -f \"\$p\"; done" \
		2>/dev/null)" || true
	[ -n "$refused" ] && warn "orphan export sweep refused to signal and left a process running: $refused"
	return 0
}

# abort_orphaned_source_backup -- end the libvirt pull-backup job a killed run
# left running on the SOURCE domain.
#
# The other half of the same wreckage, and the more damaging half. A fault that
# exits without unwinding skips vmsync's own `abortBackup` cleanup, so the
# source keeps an active block job, and libvirt allows one per domain. The next
# vmsync on this machine clears it by itself, which stage 30 proves; the stages
# calling this are about something else and must not depend on that. The harness
# broke it, so the harness clears it.
#
# Tolerant of everything: a run that died before BackupBegin has no job to
# abort, and "no job is active" is the state this wants either way.
abort_orphaned_source_backup() {
	virsh_uri "$SOURCE_URI" domjobabort "$SOURCE_DOMAIN" >/dev/null 2>&1 || true
	return 0
}

# journal_safe_key DOMAIN -- the filename component actionlog.SafeKey produces.
#
# Reimplemented here rather than asked of vmsync, and in the same order
# pkg/actionlog's own replacer lists: "%" first, so a "%" the domain really
# contains cannot be confused with one this encoding introduced, then "/" and
# then " ". A harness that guessed the filename instead would look at a path
# that does not exist and report a missing journal for every domain whose name
# has a space in it -- a failure indistinguishable from the one this stage is
# actually for.
journal_safe_key() {
	local s="$1"
	s="${s//%/%%}"
	s="${s//\//%2f}"
	s="${s// /%20}"
	printf '%s' "$s"
}

# journal_file -> the target-side path of TARGET_DOMAIN's action journal, or
# empty when the disk directory cannot be worked out.
#
# <dir of the replica's disks>/.vmsync-journal/<SafeKey(domain)>.jsonl, which
# is actionlog.Root(diskPath) joined with actionlog.File(). TARGET_DISK_PATH
# when it is set, because that is where the sync places the disks and
# therefore the journal; otherwise the directory the target domain's own disks
# are already in, which domain_disk_dir reports only when they all share one.
journal_file() {
	local dir="${TARGET_DISK_PATH:-}"
	[ -n "$dir" ] || dir="$(domain_disk_dir "$TARGET_URI" "$TARGET_DOMAIN")"
	[ -n "$dir" ] || return 0
	printf '%s/.vmsync-journal/%s.jsonl' "${dir%/}" "$(journal_safe_key "$TARGET_DOMAIN")"
}

# Stage 15: the commit barrier.
#
# Proves the property the barrier exists for, and the only one that needed a
# multi-disk domain to state: when ONE disk fails, NO disk commits.
#
# Before the barrier, each disk committed inside its own worker. Disks copy
# concurrently, so a fast disk could merge its delta into the base while a
# slow one was still transferring -- and if that slow one then failed, the
# target was left holding one disk at the new checkpoint and one at the old,
# with nothing recorded as having happened. A promotion of that replica boots
# a guest whose disks disagree about what time it is.
stage_commit_barrier() {
	log "=== Stage 15: commit barrier (one disk fails, none commit) ==="

	if [ "$DRY_RUN" != yes ]; then
		stage_needs_target_shutoff "$CSV" commit-barrier "stage commit-barrier" || return 0
		if ! command -v xmllint >/dev/null 2>&1; then
			warn "SKIP stage 15: xmllint is required to enumerate the source's disks"
			results_row "$CSV" commit-barrier precondition "" "" "" "" "" "" "SKIP xmllint unavailable"
			return 0
		fi
	fi

	local -a devs=()
	if [ "$DRY_RUN" != yes ]; then
		mapfile -t devs < <(source_qcow_devs)
		if [ "${#devs[@]}" -lt 2 ]; then
			# Not a failure, and worth saying precisely: the barrier is still
			# doing its job on this domain, there is simply no second disk for
			# it to protect, so the assertion below would pass without testing
			# anything.
			warn "SKIP stage 15: $SOURCE_DOMAIN has ${#devs[@]} qcow2 disk(s) and this stage needs at least two -- one disk cannot fail while another commits"
			results_row "$CSV" commit-barrier precondition "" "" "" "" "" "" "SKIP needs a multi-disk source domain"
			return 0
		fi
		log "source disks: ${devs[*]} -- -test=fail-last-disk will refuse ${devs[*]: -1}"
	fi

	bench_sync commit-barrier baseline -reinit
	if [ "$RUN_RC" != 0 ] && [ "$DRY_RUN" != yes ]; then
		warn "baseline full sync failed (see $RUN_LOG) -- aborting stage 15$(bench_sync_hint)"
		results_row "$CSV" commit-barrier baseline "" "" "" "" "" "" "FAIL baseline sync failed"
		return 1
	fi

	# A real delta, or the incremental below copies nothing, the fault never
	# fires, and the stage passes having tested nothing -- the same vacuous
	# pass stage 13 documents.
	local dirtied=no
	# Stage 13's line, DRY_RUN prefix and all, and for the same reason: this
	# stage guards inline rather than returning early. Here the cost of not
	# waiting is the SKIP below -- "could not dirty the guest" -- which reads
	# as the operator's guest being broken when it is the harness having
	# asked while the agent was still coming up.
	[ "$DRY_RUN" != yes ] && [ "$GUEST_DIRTY" = yes ] && { wait_for_guest_agent || true; }
	if [ "$DRY_RUN" != yes ] && [ "$GUEST_DIRTY" = yes ] && guest_exec_available; then
		if guest_dirty; then
			dirtied=yes
		fi
	fi
	if [ "$DRY_RUN" != yes ] && [ "$dirtied" != yes ]; then
		warn "SKIP stage 15: could not dirty the guest (${GUEST_EXEC_WHY:-GUEST_DIRTY=no}), so the incremental would copy nothing and the fault would never fire"
		results_row "$CSV" commit-barrier precondition "" "" "" "" "" "" "SKIP could not produce a delta"
		return 0
	fi

	local before after
	if [ "$DRY_RUN" != yes ]; then
		before="$(target_base_fingerprints)"
		log "target bases before the failing run: $(printf '%s' "$before" | tr '\n' '|')"
	fi

	# The run that must fail, and must leave every base untouched.
	bench_sync commit-barrier fail "-test=fail-last-disk"

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" commit-barrier dry-run "" "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	if [ "$RUN_RC" = 0 ]; then
		warn "FAIL: the sync succeeded with -test=fail-last-disk, which is supposed to fail one disk deliberately. Either the fault did not fire or its error was swallowed -- see $RUN_LOG"
		results_row "$CSV" commit-barrier fault-fires "" "" "" "" "" "" "FAIL the deliberately-failed run reported success"
		return 1
	fi

	# A non-zero exit is NOT enough on its own, and relying on it made this
	# whole stage vacuous.
	#
	# vmsync refuses an unknown -test value at flag validation and exits 2
	# before it copies anything. So against a build where fail-last-disk had
	# been removed -- or where the barrier never existed -- this run would
	# exit non-zero, no disk would be touched, the fingerprints below would be
	# trivially unchanged, and all three assertions would report PASS. The
	# stage would be green precisely when the feature was absent.
	#
	# So: prove the fault fired where it was supposed to, and prove real work
	# happened first. The fault is injected AFTER the copy and digest check,
	# so a genuine run of it leaves both markers behind.
	if ! grep -q "fail-last-disk: failing this disk deliberately" "$RUN_LOG"; then
		warn "FAIL: the run exited non-zero but never logged the fail-last-disk injection, so it failed for some OTHER reason -- most likely refused at preflight before copying anything. That would make every assertion below pass vacuously. See $RUN_LOG"
		results_row "$CSV" commit-barrier fault-fires "" "" "" "" "" "" "FAIL run failed before the fault could fire"
		return 1
	fi
	local verified_disks
	verified_disks="$(grep -c "checksum: target contents match what was sent" "$RUN_LOG" || true)"
	if [ "${verified_disks:-0}" -lt 2 ]; then
		warn "FAIL: only $verified_disks disk(s) got as far as a verified delta before the fault fired. The barrier can only be tested when at least one OTHER disk was ready to commit, so this run proves nothing. See $RUN_LOG"
		results_row "$CSV" commit-barrier fault-fires "" "" "" "" "" "" "FAIL only $verified_disks disk(s) staged; nothing for the barrier to hold back"
		return 1
	fi
	log "the fault fired after $verified_disks disks had verified deltas ready to commit"
	results_row "$CSV" commit-barrier fault-fires "" "" "" "" "" "" "PASS the run failed as intended"

	after="$(target_base_fingerprints)"
	log "target bases after the failing run: $(printf '%s' "$after" | tr '\n' '|')"

	if [ "$before" != "$after" ]; then
		# THE assertion. A changed fingerprint means a disk merged its delta
		# into its base while a sibling was failing, which is exactly the
		# mixed-checkpoint replica the barrier exists to prevent.
		warn "FAIL: a target base image changed during a run that FAILED. One disk committed while another did not, leaving this replica with its disks at different checkpoints. Before: $(printf '%s' "$before" | tr '\n' '|') After: $(printf '%s' "$after" | tr '\n' '|')"
		results_row "$CSV" commit-barrier no-partial-commit "" "" "" "" "" "" "FAIL a disk committed while another failed"
		return 1
	fi
	log "no target base image changed: one disk failing stopped every other disk from committing"
	results_row "$CSV" commit-barrier no-partial-commit "" "" "" "" "" "" "PASS no disk committed when one failed"

	# And the barrier's failure must not look like an interrupted rebuild.
	#
	# The two are opposites and the difference is exactly what
	# replica_incomplete is for. A run that discards every overlay leaves the
	# replica's bases untouched -- the assertion above just proved it -- so
	# the replica is whole, correctly described by its own metadata, and
	# promotable. An interrupted FULL copy leaves half-written bases under
	# metadata describing the copy they replaced, and must refuse. An
	# incremental that armed the field anyway would refuse a promotion of a
	# perfectly good replica on the day of a failover, which is the worst
	# possible time to be wrong in that direction.
	local barrier_marker
	barrier_marker="$(replica_incomplete "$TARGET_URI" "$TARGET_DOMAIN")"
	if [ -z "$barrier_marker" ]; then
		log "the discarded run left no replica_incomplete: a barrier that throws every overlay away has not touched the replica"
		results_row "$CSV" commit-barrier no-incomplete-marker 0 "" "" "" "" "" "PASS a discarded run arms nothing"
	else
		warn "FAIL: the target carries replica_incomplete='$barrier_marker' after a run the barrier discarded entirely. That run left every base exactly as it found it, so this replica is whole -- and -promote will now refuse it, naming a rebuild that never touched these disks"
		results_row "$CSV" commit-barrier no-incomplete-marker 1 "" "" "" "" "" "FAIL a discarded run left the marker armed"
	fi

	# And the barrier must not have broken the ordinary path: a clean
	# incremental has to commit, and the bases have to move. Without this the
	# stage would pass just as happily against a vmsync that had stopped
	# committing altogether.
	if ! guest_dirty; then
		warn "could not dirty the guest again -- skipping the recovery sub-test, so this stage proved that nothing commits on failure but NOT that anything commits on success"
		results_row "$CSV" commit-barrier recovers "" "" "" "" "" "" "SKIP could not produce a second delta"
		return 0
	fi
	bench_sync commit-barrier recover
	if [ "$RUN_RC" != 0 ]; then
		warn "FAIL: a clean incremental after the deliberately-failed one did not succeed (see $RUN_LOG)$(bench_sync_hint)"
		results_row "$CSV" commit-barrier recovers "" "" "" "" "" "" "FAIL clean incremental failed after the fault run"
		return 1
	fi
	local recovered
	recovered="$(target_base_fingerprints)"
	if [ "$recovered" = "$after" ]; then
		warn "FAIL: a clean incremental reported success but no target base changed -- the barrier is discarding deltas it should be committing"
		results_row "$CSV" commit-barrier recovers "" "" "" "" "" "" "FAIL clean incremental committed nothing"
		return 1
	fi
	log "the clean incremental committed: the barrier blocks a failed run without blocking a good one"
	results_row "$CSV" commit-barrier recovers "" "" "" "" "" "" "PASS clean incremental still commits"
	return 0
}

# interrupted_reinit_state -- what a sync that refuses the replica of stage 16
# has to leave as it found it: the record of the copy that did not end, the
# checkpoint and the time the replica records, the size and the time of every
# disk file and of every file set aside beside it, and the checkpoints the
# source holds.
#
# On one line, so that two readings compare as two strings.
interrupted_reinit_state() {
	local path files=""
	while IFS= read -r path; do
		files="$files '$path' '$path'.vmsync-replaced-*"
	done < <(target_disk_paths)
	printf '%s|%s|%s|' "$(replica_incomplete "$TARGET_URI" "$TARGET_DOMAIN")" \
		"$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)" \
		"$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_sync_timestamp)"
	# A disk with nothing set aside leaves its pattern unmatched, which stat
	# says and ends on: neither is this function's to pass on.
	[ -z "$files" ] || ssh_host_cmd "$TARGET_HOST" "stat -c '%n %s %Y' $files" 2>/dev/null | tr '\n' ';' || true
	printf '|%s' "$(virsh_uri "$SOURCE_URI" checkpoint-list "$SOURCE_DOMAIN" --name 2>/dev/null | grep -v '^$' | tr '\n' ' ')"
}

# interrupted_reinit_ordinary_sync SC STAMP -- what a sync that nobody asked
# to rebuild does with the replica an interrupted rebuild left, which is what
# a scheduler runs next. STAMP is the one the replica records its disks as
# set aside with.
#
# Such a sync is refused whatever check meets the replica first, and that
# check decides what an operator reads. A half-written base is newer than the
# last sync, so the file-time check blames the clocks; where the source's
# chain is gone the run is parentless, and the preflight speaks of a full
# sync nobody requested. The record is what is wrong. So the sync has to name
# it, in the words the promotion uses for it, with the set aside that goes
# with it -- and exit 1, which is a failure -reinit-after-failures counts:
# the 75 of a sync that stands down is not.
#
# And a sync that is refused changes nothing: not the record, not what the
# replica says of itself, not a disk or a file set aside, and not the
# source's chain of checkpoints. The state has to hold a file with STAMP in
# its name for that to count, so that two readings of a target that does not
# answer are not taken for two equal states.
#
# A function of its own, so that the self-test runs it against a played pair.
interrupted_reinit_ordinary_sync() {
	local sc="$1" stamp="$2" ok before after
	before="$(interrupted_reinit_state)"
	bench_sync "$sc" ordinary-sync
	after="$(interrupted_reinit_state)"
	if [ "$RUN_RC" = 1 ] && grep_q 'a full copy of this replica was STARTED and never recorded as finished' "$RUN_LOG" && grep_q -F ".vmsync-replaced-$stamp" "$RUN_LOG"; then ok=0; else ok=1; fi
	fo_check "$sc" "an ordinary sync refuses the interrupted rebuild and names it" "$ok" \
		"exit=$RUN_RC, want 1, and $RUN_LOG has to say 'a full copy of this replica was STARTED and never recorded as finished' and name what was set aside as '.vmsync-replaced-$stamp'. A sync refused for another reason sends an operator after that reason: the clocks, a disk that is in the way, a file that is gone. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
	if [ "$after" = "$before" ] && [[ "$before" == *".vmsync-replaced-$stamp"* ]]; then ok=0; else ok=1; fi
	fo_check "$sc" "the refused sync changed nothing on the target or the source" "$ok" \
		"before it: '$before' after it: '$after'. Each is the record; last_checkpoint; last_sync_timestamp; every disk and every file set aside with its size and time; and the source's checkpoints -- and has to hold a file named with '.vmsync-replaced-$stamp'. A sync that refuses this replica is not a rebuild; so it leaves all of that as it was"
}

# --- Stage 16: an interrupted rebuild ----------------------------------------
#
# The stage for the one failure a promotion would otherwise accept without a
# word.
#
# A full copy -- `-reinit`, `-force-clean`, or any sync whose computed parent
# is empty -- renames the good replica disks aside and writes NEW base images
# directly, with no overlay to commit at the end, while the target domain keeps
# its OLD metadata until the very last write. A run killed in that window
# leaves the target saying last_checkpoint=<old>, last_sync_timestamp=<old>,
# replica_source=<set>, failure_count=0. Every one of those is true about the
# replica the copy REPLACED and false about the half-written image sitting on
# the disks, so pkg/failover's evidence check finds nothing wrong and -promote
# would boot a half-written machine reporting an ordinary data-loss window --
# while the complete copy sits unread in the .vmsync-replaced-<unix> files
# beside it.
#
# replica_incomplete closes that, and this is the only place the closure is
# proven against a real interruption rather than against a struct literal in a
# unit test. That distinction is not academic here: the promotion gate is split
# across two packages -- pkg/failover decides from a struct, and the promote
# command has to fill that struct in from the domain -- and a field missing
# from that mapping costs nothing at build time while disabling the refusal at
# run time. It is exactly what happened to the verify record once already.
#
# It needs vmsync's own -test=die-writing-base and cannot be done any other
# way: the window is inside one process, between a qemu-img create and a
# metadata write, with no I/O an external harness could interrupt at the right
# moment. A fault that exited right after the `mv` would land in a state
# -promote ALREADY refuses on (disks missing), so the stage would be green
# precisely when the feature was absent.
#
# Before the promotions it asks what an ordinary sync does with that replica:
# see interrupted_reinit_ordinary_sync.
stage_interrupted_reinit() {
	log "=== Stage 16: an interrupted rebuild must not be promotable ==="
	local sc=interrupted-reinit
	local fo_ok=0
	# -promote and -update-role act on the host they run on, so the target
	# host is addressed with its own LOCAL uri, never TARGET_URI.
	local local_uri="qemu:///system"

	if [ "$DRY_RUN" = yes ]; then
		# rename here too, purely so the command lines --dry-run prints are
		# the ones a real run would use. This stage overrides
		# REPLACED_DISK_ACTION for its own syncs (see below for why it has
		# to), and a dry run that printed the harness's usual `delete` would
		# be advertising a command that cannot test what this stage tests.
		IR_SAVED_REPLACED_DISK_ACTION="$REPLACED_DISK_ACTION"
		REPLACED_DISK_ACTION=rename
		bench_sync "$sc" baseline -reinit
		bench_sync "$sc" fault -reinit "-test=$VMSYNC_TEST_DIE_WRITING_BASE"
		bench_sync "$sc" ordinary-sync
		REPLACED_DISK_ACTION="$IR_SAVED_REPLACED_DISK_ACTION"
		fo_check "$sc" "the rebuild dies instead of completing" 0
		fo_check "$sc" "the interrupted rebuild left a replica_incomplete record" 0
		fo_check "$sc" "an ordinary sync refuses the interrupted rebuild and names it" 0
		fo_check "$sc" "promoting an interrupted rebuild is refused" 0
		fo_check "$sc" "-force-promote still gets through" 0
		fo_check "$sc" "putting the aside files back restores the complete replica exactly" 0
		fo_check "$sc" "a completed rebuild clears the record" 0
		return 0
	fi

	# -promote refuses a remote libvirt URI by design -- that is what keeps a
	# failover working when the other site is unreachable -- so it has to run
	# ON the target host. Saying so beats letting the attempt fail: a promote
	# that could not be run at all exits non-zero exactly like one that was
	# refused, and telling those two apart is most of what this stage does.
	if [ -z "${TARGET_VMSYNC_BIN:-}" ]; then
		warn "SKIP stage 16: TARGET_VMSYNC_BIN is not set in $CONF, and -promote must run ON $TARGET_HOST. What -promote does with an interrupted rebuild is the entire stage, so there is nothing here to test without it."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP TARGET_VMSYNC_BIN unset"
		return 0
	fi

	stage_needs_target_shutoff "$CSV" "$sc" "stage interrupted-reinit" || return 0
	reset_pair_state "$sc"
	require_target_syncable "$sc" || return 0

	# rename, whatever bench.conf says, and this is not a preference.
	#
	# The refusal's one-line recovery is "put the .vmsync-replaced-<stamp>
	# files back", and with -replaced-disk-action=delete there are none: the
	# value carries no aside= at all and the wording deliberately branches to
	# say so rather than sending an operator hunting for files that were never
	# created. This harness defaults to delete so a long run does not fill the
	# target's filesystem (see REPLACED_DISK_ACTION near the top), which would
	# turn the three assertions this stage is built around into skips.
	#
	# A global rather than a local, because the cleanup that restores it also
	# runs from an EXIT trap, which may fire when this function is no longer
	# on the stack and its locals no longer exist.
	IR_SAVED_REPLACED_DISK_ACTION="$REPLACED_DISK_ACTION"
	REPLACED_DISK_ACTION=rename

	# The backstop for everything below. This stage promotes the target three
	# times and is responsible for putting it back each time; a die, a Ctrl+C
	# or a failed way back would otherwise leave it promoted, and a promoted
	# target refuses every sync in the estate -- not just this harness's later
	# stages. An EXIT trap rather than RETURN for the reason stages 6 and 7
	# give: RETURN does not fire on a die or on a signal, and those are
	# precisely the cases that would leave it behind.
	IR_PROMOTED=no
	IR_CLEANED=no
	interrupted_reinit_cleanup() {
		[ "$IR_CLEANED" = yes ] && return 0
		IR_CLEANED=yes
		REPLACED_DISK_ACTION="$IR_SAVED_REPLACED_DISK_ACTION"
		# Again here as the backstop: the inline call after the fault run
		# covers the ordinary path, and this covers a die or a Ctrl+C landing
		# between the fault and it. Running it twice costs one ssh and finds
		# nothing the second time.
		kill_orphaned_target_exports
		abort_orphaned_source_backup

		# Displaced sets are REPORTED here and never removed, which is the
		# opposite of what a cleanup usually does and is the only correct
		# behaviour for this stage. Every path that reaches this with one still
		# present -- a baseline that failed, a fault that did not fire, a
		# missing replica_incomplete record, a heal that died after its rename,
		# or a Ctrl+C anywhere between the fault and the mv-back -- is a path
		# where that set is the complete replica and the ordinary disk names
		# hold part-written bases. Removing it would destroy the pair; saying
		# nothing is how the next stage inherits a broken one with no cause
		# named anywhere. The three sweeps in the body are the only three
		# moments where a set is provably litter, and they are already there.
		#
		# Counted without claiming authorship: this reads the replica's disk
		# directory, so it cannot tell this stage's sets from another's, and a
		# count is all the operator needs to know something is there.
		if [ -n "${TARGET_DISK_PATH:-}" ]; then
			# `|| ir_left=0` because this is an ASSIGNMENT, whose status is
			# the substitution's, and under pipefail an ssh that cannot reach
			# the target returns 255 through it. This function also runs from
			# the EXIT trap, where errexit is live -- so without the fallback a
			# target that has gone away would abort the cleanup here, BEFORE
			# the promotion is cleared, which is the one thing it must always
			# do. target_aside_count has the same pipeline and does not need
			# this, because its callers read it inside `[ ... ]`, where a failed
			# substitution is just an empty string.
			local ir_left
			ir_left="$(run_shell_on "$TARGET_HOST" no "ls -d ${TARGET_DISK_PATH}/*.vmsync-replaced-* 2>/dev/null | wc -l" 2>/dev/null | tr -d '[:space:]')" || ir_left=0
			if [ "${ir_left:-0}" -gt 0 ]; then
				warn "stage 16 is on its way out and there are ${ir_left} displaced disk image(s) in $TARGET_DISK_PATH on $TARGET_HOST. On the paths that reach here with any, they are the COMPLETE replica and the files under the ordinary disk names are half-written -- so do not delete them. Put them back with 'mv -f <disk>.vmsync-replaced-<stamp> <disk>' on $TARGET_HOST, or re-run a full sync with -reinit, which rebuilds the bases and makes them disposable."
				# INFO in both fields, like the one other informational row in
				# this file: stage_verdict grades on a FAIL/PASS/SKIP/N-A
				# prefix, and this is not a check -- the paths that reach here
				# have already recorded the failure or the skip that is the
				# real finding. Grading it as any of the four would either
				# invent a failure or inflate the skip count; what it is for is
				# surviving in report.md, which an ungraded row does.
				results_row "$CSV" interrupted-reinit cleanup INFO "" "" "" "" "" "INFO ${ir_left} displaced disk image(s) left on the target -- the complete replica; do not delete"
			fi
		fi

		[ "$IR_PROMOTED" = yes ] || return 0
		if clear_target_promotion; then
			log "stage 16: the target is back to role=target"
		else
			warn_target_still_promoted
		fi
	}
	trap 'interrupted_reinit_cleanup' EXIT

	# --- baseline: a complete replica worth losing --------------------------
	bench_sync "$sc" baseline -reinit
	if [ "$RUN_RC" != 0 ]; then
		warn "baseline full sync failed (see $RUN_LOG) -- aborting stage 16 before anything is interrupted$(bench_sync_hint)"
		results_row "$CSV" "$sc" baseline "" "" "" "" "" "" "FAIL baseline sync failed"
		interrupted_reinit_cleanup
		trap - EXIT
		return 1
	fi

	# Guest writes between the baseline and the interrupted rebuild, so the
	# copy in the aside files is demonstrably not the same bytes the
	# half-written one holds.
	#
	# NOT a precondition, unlike stage 15's: a full copy writes every allocated
	# byte whether the guest moved or not, so the fault fires either way. This
	# only makes the recovery assertion further down a comparison of two
	# genuinely different copies rather than of two copies of the same data.
	[ "$GUEST_DIRTY" = yes ] && { wait_for_guest_agent || true; }
	if [ "$GUEST_DIRTY" = yes ] && guest_exec_available; then
		guest_dirty || warn "could not dirty the guest; the assertions below still hold, they just compare copies that may be identical"
	else
		log "   (guest-exec unavailable: ${GUEST_EXEC_WHY:-GUEST_DIRTY=no} -- the rebuild will copy the same bytes the baseline did)"
	fi

	# The baseline above renamed its own predecessor aside, and this stage is
	# about to assert "exactly ONE aside file per disk". Leaving that set
	# behind would fail that assertion for a reason that has nothing to do
	# with vmsync.
	sweep_replaced_disks

	local -a disks=()
	mapfile -t disks < <(target_disk_paths)
	if [ "${#disks[@]}" -eq 0 ]; then
		warn "SKIP stage 16: no target disk path could be resolved from $TARGET_DOMAIN's own XML via $TARGET_URI, so the aside files cannot be found or counted"
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP target disk paths unresolved"
		interrupted_reinit_cleanup
		trap - EXIT
		return 0
	fi

	local cp_before sync_before fingerprints_before
	cp_before="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
	sync_before="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_sync_timestamp)"
	fingerprints_before="$(target_base_fingerprints)"
	log "before the interrupted rebuild: last_checkpoint='$cp_before' disks=${disks[*]}"

	# --- the interruption ---------------------------------------------------
	bench_sync "$sc" fault -reinit "-test=$VMSYNC_TEST_DIE_WRITING_BASE"
	local fault_log fault_rc
	fault_log="$RUN_LOG"
	fault_rc="$RUN_RC"

	# Immediately, before anything else looks at the target. The fault exits
	# without unwinding, so the target-side qemu-nbd it started is still there
	# holding a disk file open -- see kill_orphaned_target_exports for why
	# leaving it costs a process and a disk's worth of space per run.
	kill_orphaned_target_exports
	# And the source's backup job, for a sharper reason: every later sync of
	# this domain refuses while it is active, so leaving it would fail the
	# stages after this one for a cause that has nothing to do with them.
	abort_orphaned_source_backup

	if [ "$fault_rc" != 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the rebuild dies instead of completing" "$fo_ok" \
		"vmsync exited 0 under -test=$VMSYNC_TEST_DIE_WRITING_BASE, which is supposed to kill it -- see $fault_log"

	# A non-zero exit proves nothing on its own, and resting on it would make
	# this entire stage vacuous. vmsync refuses an unknown -test value at flag
	# validation and exits 2 having touched nothing at all, so against a build
	# where this fault had been renamed or removed the run would exit
	# non-zero, the target would be untouched, and several assertions below
	# would pass trivially -- green precisely when the feature was gone. The
	# line the injection itself writes is what proves it fired, and where.
	local fired=no
	if grep -q "$VMSYNC_TEST_DIE_WRITING_BASE: killing this process NOW" "$fault_log" 2>/dev/null; then
		fired=yes
		fo_ok=0
	else
		fo_ok=1
	fi
	fo_check "$sc" "the fault fired after a base had been written" "$fo_ok" \
		"the run ended (exit $fault_rc) without logging the injection, so it stopped for some OTHER reason -- refused at flag validation, refused at preflight, or failed before writing anything. Any of those would leave the target in a state -promote already refuses on, and every check below would report a pass for a refusal that was never exercised. See $fault_log"

	if [ "$fired" != yes ]; then
		warn "the interrupted-rebuild state was never reached, so the remaining checks are skipped rather than reported as a wall of separate failures -- fix that first, nothing here can say anything until the fault fires"
		results_row "$CSV" "$sc" interruption_dependent_checks "" "" "" "" "" "" "SKIP the fault did not fire"
		interrupted_reinit_cleanup
		trap - EXIT
		return 0
	fi

	# 137 specifically, not merely non-zero. An orderly failure would have
	# stopped the exports, discarded what it wrote and recorded an outcome --
	# none of which a power cut, an OOM kill or vmsync's own SIGTERM handler
	# does, and none of which leaves the state this stage is about.
	if [ "$fault_rc" = 137 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the rebuild was killed rather than failed, so nothing unwound" "$fo_ok" \
		"exit $fault_rc, want 137 -- a run that unwound tidily would be testing the recovery path instead of the one there is no recovery from"

	# --- what the target says about itself now ------------------------------
	local marker stamp verb aside_keys
	marker="$(replica_incomplete "$TARGET_URI" "$TARGET_DOMAIN")"
	if [ -n "$marker" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the interrupted rebuild left a replica_incomplete record" "$fo_ok" \
		"there is none on $TARGET_DOMAIN, so -promote has nothing to refuse on and would accept these half-written disks reporting an ordinary data-loss window -- the exact defect this field exists to close"

	if [ -z "$marker" ]; then
		warn "nothing was recorded on the target, so every check that reads that record is skipped rather than reported separately"
		results_row "$CSV" "$sc" record_dependent_checks "" "" "" "" "" "" "SKIP no replica_incomplete was written"
		interrupted_reinit_cleanup
		trap - EXIT
		return 0
	fi
	log "replica_incomplete: $marker"

	# In the PERSISTENT definition, which is the only copy that outlives the
	# process that wrote it and the only one -promote reads. Asserted against
	# `dumpxml --inactive` rather than through the metadata API because that
	# is also the command the runbook sends an operator to during an incident:
	# a record only the API can see is one nobody finds.
	if virsh_uri "$TARGET_URI" dumpxml "$TARGET_DOMAIN" --inactive 2>/dev/null | grep_q 'replica_incomplete'; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the record is in the domain's persistent definition" "$fo_ok" \
		"virsh dumpxml --inactive $TARGET_DOMAIN does not mention replica_incomplete, so whatever the metadata API just returned would not survive a libvirtd restart -- and -promote reads the inactive definition"

	verb="$(replica_incomplete_key "$marker" verb)"
	if [ "$verb" = reinit ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the record names the verb that was interrupted" "$fo_ok" \
		"verb='$verb' in '$marker', want 'reinit' -- the refusal quotes this back, and an operator who cannot tell an interrupted reinit from an interrupted restore cannot tell which recovery applies"

	stamp="$(replica_incomplete_key "$marker" aside)"
	aside_keys="$(replica_incomplete_key_count "$marker" aside)"
	if [ -n "$stamp" ] && [ "$aside_keys" = 1 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the record carries exactly ONE aside stamp" "$fo_ok" \
		"aside appears ${aside_keys:-0} time(s) in '$marker'. This field is single-valued and never appended to, and a second stamp would name a second displaced set that does not exist -- leaving the refusal unable to say which files to put back"

	# The rest of the metadata must be untouched, and that is the point rather
	# than a detail. That last_checkpoint, last_sync_timestamp and the others
	# still look perfectly healthy is the whole reason this replica is
	# promotable without the refusal; a stage where the rebuild had cleared
	# them would be proving the refusal against a target that the ordinary
	# evidence checks would have caught on its own.
	local cp_after sync_after
	cp_after="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
	sync_after="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_sync_timestamp)"
	if [ -n "$cp_after" ] && [ "$cp_after" = "$cp_before" ] && [ "$sync_after" = "$sync_before" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the rest of the metadata still describes the REPLACED replica" "$fo_ok" \
		"last_checkpoint '$cp_before' -> '$cp_after' and last_sync_timestamp '$sync_before' -> '$sync_after'; both must be unchanged, because the refusal is the only thing standing between those healthy-looking fields and a promoted half-written disk"

	# --- the aside files ----------------------------------------------------
	# One stamp names one displaced machine. Two stamps across a multi-disk
	# domain name no coherent set at all, and the refusal could then tell an
	# operator nothing useful about what to put back.
	local path listing n aside_bad=0 aside_detail=""
	for path in "${disks[@]}"; do
		listing="$(ssh_host_cmd "$TARGET_HOST" "ls -1 '${path}'.vmsync-replaced-* 2>/dev/null || true")"
		n="$(printf '%s' "$listing" | grep -c . || true)"
		if [ "${n:-0}" != 1 ]; then
			aside_bad=$((aside_bad + 1))
			aside_detail="${aside_detail}${aside_detail:+; }$path has ${n:-0} aside file(s)"
			continue
		fi
		if [ "$listing" != "${path}.vmsync-replaced-${stamp}" ]; then
			aside_bad=$((aside_bad + 1))
			aside_detail="${aside_detail}${aside_detail:+; }$listing does not carry the stamp $stamp the record names"
		fi
	done
	if [ "$aside_bad" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "every disk has exactly one aside file and they all share that one stamp" "$fo_ok" \
		"$aside_detail"

	# --- the ordinary sync --------------------------------------------------
	# Here, while everything the interruption left is where it left it, and
	# before the promotions below move the replica's role about.
	interrupted_reinit_ordinary_sync "$sc" "$stamp"

	# --- the refusal --------------------------------------------------------
	local role_before role_after refuse_log refuse_rc
	role_before="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"

	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" refuse-promote \
		-promote -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN" \
		-promote-mode forced -promoted-by bench-harness
	refuse_log="$RUN_LOG"
	refuse_rc="$RUN_RC"

	if [ "$refuse_rc" != 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "promoting an interrupted rebuild is refused" "$fo_ok" \
		"-promote exited 0 against a replica a rebuild was part-way through replacing, so a half-written image becomes production with nobody asked to override anything -- see $refuse_log"

	# Not satisfied by the exit code, deliberately. A promote that never ran
	# -- wrong path, unreadable domain, a libvirt that would not answer --
	# exits non-zero too, and so does one refused over some unrelated piece of
	# missing evidence. Accepting any of those would record this interlock as
	# working on a run where it was never consulted.
	if grep -q 'a full copy of this replica was STARTED and never recorded as finished' "$refuse_log" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the refusal names the interrupted rebuild, not something else" "$fo_ok" \
		"-promote failed (exit $refuse_rc) but never said so in those terms, so something else stopped it and the record was very possibly never read. See $refuse_log"

	if grep -qF ".vmsync-replaced-$stamp" "$refuse_log" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the refusal names the aside files by their exact stamp" "$fo_ok" \
		"'.vmsync-replaced-$stamp' does not appear in $refuse_log. That suffix is the entire recovery and it exists nowhere else on this host: without it an operator is told their replica is unusable and not that the complete one is lying beside it"

	# Refused has to mean nothing was written. A domain left promoted by a run
	# that called itself refused is worse than either outcome alone: the
	# replica is serving and the only record of how it got there says it was
	# not allowed to. Compared against the role read BEFORE the attempt, not
	# against the literal "promoted", because vmsync_meta_field swallows every
	# error it meets and an unreadable domain would satisfy the negative form
	# without anything having been looked at.
	role_after="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)"
	if [ "$role_after" = "$role_before" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the refused promotion wrote nothing" "$fo_ok" \
		"replication_role moved from '$role_before' to '$role_after', so the refusal is cosmetic -- and at 'promoted' every sync into this domain is refused as well"

	# --- and the way past ---------------------------------------------------
	# An interlock with no supported override is one an operator routes around
	# by hand during an outage. This one must let them through -- the
	# half-written copy may genuinely be all that is left -- and it must say
	# what it is overriding and stop claiming to know how much data is being
	# given up.
	local force_log force_rc
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" force-promote \
		-promote -force-promote -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN" \
		-promote-mode forced -promoted-by bench-harness
	force_log="$RUN_LOG"
	force_rc="$RUN_RC"
	# Armed the moment the promotion may have taken, so the EXIT trap can put
	# the role back if anything between here and the restore below ends the
	# run instead.
	[ "$force_rc" = 0 ] && IR_PROMOTED=yes

	if [ "$force_rc" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "-force-promote still gets through" "$fo_ok" \
		"-force-promote failed too (exit $force_rc), so the documented way past this refusal does not work and an operator facing a real outage has no supported way to boot the only copy they have -- see $force_log"

	if grep -q 'promoted despite' "$force_log" 2>/dev/null \
		&& grep -q 'a full copy of this replica was STARTED and never recorded as finished' "$force_log" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the override records exactly what it overrode" "$fo_ok" \
		"$force_log does not carry both 'promoted despite' and the interrupted-rebuild finding, so this override is indistinguishable in the log from an ordinary promotion of a healthy replica -- which is the only thing separating a considered decision from a mistake when somebody reads this domain a week later"

	if [ "$force_rc" = 0 ]; then
		# The window must go UNKNOWN, not merely wide. A number here would be
		# computed from a checkpoint describing the copy this rebuild
		# replaced and printed beside disks holding something else: a
		# measurement of a replica that does not exist, which reads as
		# reassurance.
		if grep -q 'data_loss=unknown' "$force_log" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the forced promotion reports the data-loss window as UNKNOWN" "$fo_ok" \
			"no 'data_loss=unknown' in $force_log -- a figure derived from the replaced replica's own checkpoint would be a measurement of something that is no longer on these disks"
	else
		results_row "$CSV" "$sc" forced_window "" "" "" "" "" "" "SKIP the forced promotion did not happen"
	fi

	retarget_promoted_target "$sc" role-back-after-force "$local_uri"
	if [ "$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)" = target ]; then
		IR_PROMOTED=no
	else
		warn_target_still_promoted
	fi

	# Undoing the promotion must not take the finding with it. -update-role
	# clears the promotion record, which is its job; if it cleared this too,
	# one command that repairs nothing would make the next -promote accept the
	# same half-written disks.
	marker="$(replica_incomplete "$TARGET_URI" "$TARGET_DOMAIN")"
	if [ -n "$marker" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "undoing the promotion does not clear the finding" "$fo_ok" \
		"replica_incomplete is gone after -update-role=target, so the one record saying these disks are half-written can be erased by a command that does not touch them"

	# --- the recovery the refusal names -------------------------------------
	local fingerprints_broken fingerprints_restored
	fingerprints_broken="$(target_base_fingerprints)"
	if [ "$fingerprints_broken" != "$fingerprints_before" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the interrupted rebuild really did displace the replica" "$fo_ok" \
		"every target base is exactly where it was before the rebuild started, so nothing was replaced and the recovery below would be putting back a replica that never left. Before: $(printf '%s' "$fingerprints_before" | tr '\n' '|') now: $(printf '%s' "$fingerprints_broken" | tr '\n' '|')"

	local restore_failed=0
	for path in "${disks[@]}"; do
		ssh_host_cmd "$TARGET_HOST" "mv -f '${path}.vmsync-replaced-${stamp}' '${path}'" >/dev/null 2>&1 \
			|| restore_failed=$((restore_failed + 1))
	done
	if [ "$restore_failed" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the aside files can be put back over the disks" "$fo_ok" \
		"$restore_failed of ${#disks[@]} rename(s) failed on $TARGET_HOST -- this single line is what the refusal exists to be able to print"

	# Same inode moved back, so mtime, size and allocated blocks all return to
	# their exact previous values -- which the base created seconds later
	# cannot match by accident. It is the same evidence stage 15 rests on, and
	# it is why no digest of a multi-gigabyte disk is needed here.
	fingerprints_restored="$(target_base_fingerprints)"
	if [ "$fingerprints_restored" = "$fingerprints_before" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "putting the aside files back restores the complete replica exactly" "$fo_ok" \
		"after: $(printf '%s' "$fingerprints_restored" | tr '\n' '|') before: $(printf '%s' "$fingerprints_before" | tr '\n' '|')"

	# And it is STILL refused, which is the honest half of this recovery and
	# worth asserting rather than glossing over. A rename on the target host
	# tells vmsync nothing: the field is cleared by the write that records a
	# successful copy and by nothing else. So an operator who needs the
	# replica live during the outage forces the promotion -- and now boots the
	# COMPLETE copy rather than a half-written one -- while an operator with
	# time re-runs the rebuild.
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" refuse-after-restore \
		-promote -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN" \
		-promote-mode forced -promoted-by bench-harness
	if [ "$RUN_RC" != 0 ] \
		&& grep -q 'a full copy of this replica was STARTED and never recorded as finished' "$RUN_LOG" 2>/dev/null; then
		fo_ok=0
	else
		fo_ok=1
	fi
	fo_check "$sc" "restoring the files by hand does not clear the record" "$fo_ok" \
		"a plain -promote came back with exit $RUN_RC after the aside files were renamed back. Nothing on this host can tell that a rename happened, so a record a rename could clear would be a record any rename could clear -- see $RUN_LOG"

	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" force-promote-restored \
		-promote -force-promote -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN" \
		-promote-mode forced -promoted-by bench-harness
	[ "$RUN_RC" = 0 ] && IR_PROMOTED=yes
	if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the restored replica can still be promoted during the outage" "$fo_ok" \
		"-force-promote failed (exit $RUN_RC) against the complete replica the aside files just put back, so the documented recovery ends with a copy nobody can boot -- see $RUN_LOG"

	retarget_promoted_target "$sc" role-back-after-recovery "$local_uri"
	if [ "$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)" = target ]; then
		IR_PROMOTED=no
	else
		warn_target_still_promoted
	fi

	# --- and the rebuild, run to completion ---------------------------------
	# The refusal has to lift itself. There is deliberately no flag that
	# clears this field, so a rebuild that finishes is the whole cure -- and a
	# field that outlived one would leave every replica in the estate
	# force-only from its first interrupted run onwards, which turns a safety
	# refusal into noise operators learn to pass -force-promote past.
	sweep_replaced_disks
	bench_sync "$sc" heal -reinit
	local heal_sync_rc
	heal_sync_rc="$RUN_RC"
	if [ "$heal_sync_rc" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "an interrupted rebuild can simply be re-run" "$fo_ok" \
		"the repeat -reinit failed (exit $heal_sync_rc)$(bench_sync_hint) -- see $RUN_LOG"

	marker="$(replica_incomplete "$TARGET_URI" "$TARGET_DOMAIN")"
	if [ -z "$marker" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "a completed rebuild clears the record" "$fo_ok" \
		"replica_incomplete is still '$marker' after a sync that reported success, so this replica stays force-only for ever"

	local heal_log heal_rc
	vmsync_on_host "$TARGET_HOST" no "$TARGET_VMSYNC_BIN" "$sc" promote-after-heal \
		-promote -target-uri "$local_uri" -target-domain "$TARGET_DOMAIN" \
		-promote-mode forced -promoted-by bench-harness
	heal_log="$RUN_LOG"
	heal_rc="$RUN_RC"
	[ "$heal_rc" = 0 ] && IR_PROMOTED=yes

	# The false-positive guard, and the reason this sub-test is not optional:
	# a refusal that fired on every replica would pass every assertion above
	# and cost a real failover the one thing it needs.
	if [ "$heal_rc" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "a plain promote is accepted again once the rebuild finished" "$fo_ok" \
		"-promote was refused (exit $heal_rc) against a replica a full sync had just completed -- see $heal_log"

	if [ "$heal_rc" = 0 ]; then
		if grep -q 'data_loss=unknown' "$heal_log" 2>/dev/null; then fo_ok=1; else fo_ok=0; fi
		fo_check "$sc" "and its data-loss window is measured rather than unknown" "$fo_ok" \
			"the promotion reported an unknown window, so something is still being treated as an evidence problem on a replica that was rebuilt successfully moments ago -- see $heal_log"
	else
		results_row "$CSV" "$sc" healed_window "" "" "" "" "" "" "SKIP the promotion after the heal did not happen"
	fi

	retarget_promoted_target "$sc" role-back "$local_uri"
	if [ "$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replication_role)" = target ]; then
		IR_PROMOTED=no
	else
		warn "the way back did not take, so this stage is leaving the pair unusable rather than as it found it"
		warn_target_still_promoted
	fi

	# The aside set this stage's own heal left behind: full-size copies that
	# nothing reaps, on a filesystem the following stages still need.
	#
	# ONLY IF THAT HEAL SUCCEEDED, and the gate is the whole point. A -reinit
	# renames each replica disk aside BEFORE writing its new base, so a heal
	# that died after the rename leaves that set as the only complete copy of
	# the replica -- the very copy the mv-back above restored and then proved
	# exact, now sitting beside part-written bases with nothing after this line
	# to rebuild them. Swept unconditionally, this line deleted it: the one
	# thing this stage must never do, on the one path where it mattered.
	#
	# What is left when the heal failed is reported instead, by
	# interrupted_reinit_cleanup, which runs on every way out of this stage.
	if [ "$heal_sync_rc" = 0 ]; then
		sweep_replaced_disks
	fi

	if [ "$FAILOVER_FAILURES" -eq 0 ]; then
		log "=== Stage 16: every interrupted-rebuild assertion passed ==="
	fi

	interrupted_reinit_cleanup
	trap - EXIT
	return 0
}

# --- Stage 17: the action journal --------------------------------------------
#
# Cheap, and in the DEFAULT list because of what it guards rather than because
# of what it proves.
#
# The journal's whole value is the record of an action that DIED: a run killed
# by SIGTERM (whose handler calls os.Exit, so nothing deferred runs), a dropped
# link or a power cut writes its intent and then nothing at all, and that
# unmatched intent IS the evidence. Nothing branches on it -- it is evidence,
# never an input to a decision -- which is exactly why nothing else in this
# harness would notice it quietly ceasing to be written. An estate whose
# journals had stopped would look identical to one where nothing ever crashed,
# and every other stage here would keep reporting PASS.
#
# So this asserts the ordinary case, which is the one that CAN be asserted
# from outside: a sync that finishes leaves an intent and a matching outcome,
# in that order, joined by (aid, seq) -- and leaves no replica_incomplete
# behind. The interrupted case is stage 16's, where the fault provides the
# death this one cannot stage.
stage_journal() {
	log "=== Stage 17: the action journal ==="
	local sc=journal
	local fo_ok=0

	if [ "$DRY_RUN" = yes ]; then
		bench_sync "$sc" sync
		fo_check "$sc" "the sync writes an intent record beside the replica" 0
		fo_check "$sc" "the intent has a matching outcome recording success" 0
		fo_check "$sc" "the intent is written BEFORE the outcome" 0
		fo_check "$sc" "a finished sync leaves no replica_incomplete behind" 0
		return 0
	fi

	stage_needs_target_shutoff "$CSV" "$sc" "stage journal" || return 0

	local jfile
	jfile="$(journal_file)"
	if [ -z "$jfile" ]; then
		warn "SKIP stage 17: could not work out which directory $TARGET_DOMAIN's disks live in on $TARGET_HOST, so there is no journal path to look at. Set TARGET_DISK_PATH in $CONF."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP journal path unresolved"
		return 0
	fi
	log "journal: $jfile on $TARGET_HOST"

	# Read past the file, never truncate it. It is append-only and shared with
	# every other stage in this run, so the assertions below are made against
	# the lines THIS sync added -- and a harness that deleted a journal to
	# make its own test easier to write would be deleting the one thing the
	# feature exists to keep.
	local before
	before="$(ssh_host_cmd "$TARGET_HOST" "wc -l < '$jfile' 2>/dev/null || echo 0" | tr -d '[:space:]')"
	case "$before" in '' | *[!0-9]*) before=0 ;; esac

	bench_sync "$sc" sync
	if [ "$RUN_RC" != 0 ]; then
		warn "FAIL: the ordinary sync this stage is built on did not succeed (see $RUN_LOG)$(bench_sync_hint)"
		results_row "$CSV" "$sc" sync-result 1 "" "" "" "" "" "FAIL the sync failed"
		return 1
	fi

	local added intent outcome aid seq res intent_line outcome_line
	added="$(ssh_host_cmd "$TARGET_HOST" "tail -n +$((before + 1)) '$jfile' 2>/dev/null || true")"

	# awk over the added lines rather than grep per record, so both line
	# numbers come out of one reading of one text and cannot disagree about
	# which record came first -- which is the whole point of the third
	# assertion below.
	intent_line="$(printf '%s\n' "$added" | awk '/"k":"intent"/ && /"verb":"sync"/ { n = NR } END { print n + 0 }')"
	intent=""
	[ "${intent_line:-0}" -gt 0 ] && intent="$(printf '%s\n' "$added" | sed -n "${intent_line}p")"

	if [ -n "$intent" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the sync writes an intent record beside the replica" "$fo_ok" \
		"that run appended nothing with k=intent and verb=sync to $jfile on $TARGET_HOST. A sync that records no intent leaves an interrupted run indistinguishable from one that never started -- see $RUN_LOG"

	if [ -z "$intent" ]; then
		results_row "$CSV" "$sc" journal_dependent_checks "" "" "" "" "" "" "SKIP no intent record to join against"
		return 0
	fi

	aid="$(json_str "$intent" aid)"
	seq="$(printf '%s' "$intent" | grep -o '"seq":[0-9]*' | head -1 | sed 's/.*://')"
	if [ -n "$aid" ] && [ -n "$seq" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the intent carries the (aid,seq) join" "$fo_ok" \
		"aid='$aid' seq='$seq' in: $intent -- the join is the PAIR, never aid alone, because one process can perform two actions under one id and joining on the id would pair one run's intent with the other's outcome"

	# The trailing comma in the seq match is not decoration: "seq":1 is a
	# prefix of "seq":10, and the next key is always "at", so anchoring on the
	# separator is what stops a tenth action's outcome being read as the
	# first's.
	outcome_line="$(printf '%s\n' "$added" \
		| awk -v a="\"aid\":\"$aid\"" -v s="\"seq\":$seq," '/"k":"outcome"/ && index($0, a) && index($0, s) { n = NR } END { print n + 0 }')"
	outcome=""
	[ "${outcome_line:-0}" -gt 0 ] && outcome="$(printf '%s\n' "$added" | sed -n "${outcome_line}p")"
	res="$(json_str "$outcome" res)"

	if [ -n "$outcome" ] && [ "$res" = ok ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the intent has a matching outcome recording success" "$fo_ok" \
		"no outcome with aid=$aid seq=$seq and res=ok among the lines that run added (got res='$res'). An unmatched intent is what the reader reports as a run that died mid-action, so a sync that finished and left one would manufacture the exact finding this journal exists to report"

	if [ "${outcome_line:-0}" -gt "${intent_line:-0}" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the intent is written BEFORE the outcome" "$fo_ok" \
		"intent on line ${intent_line:-0} and outcome on line ${outcome_line:-0} of what that run appended. Order is the mechanism, not a formatting detail: an intent flushed at exit would be removed by precisely the events worth recording"

	local marker
	marker="$(replica_incomplete "$TARGET_URI" "$TARGET_DOMAIN")"
	if [ -z "$marker" ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "a finished sync leaves no replica_incomplete behind" "$fo_ok" \
		"the target still carries replica_incomplete='$marker' after a sync that reported success. It is cleared by the same write that records the success, so one standing here means every -promote of this replica is refused until another sync clears it"

	return 0
}

# Stage 18: two target domains in one directory.
#
# Restore points are keyed by the target DOMAIN, not by the DIRECTORY the
# replica's disks live in. Keying them by the directory would give every domain
# replicating into one -target-disk-path a single shared store, with every
# policy decision taken over the union of their points. Four distinct failures
# follow from that, and this stage proves each is closed:
#
#   1. STARVATION. An interval floor measured against the newest point in the
#      whole directory lets one domain's point satisfy another's floor. With a
#      staggered cron the same domain loses every time: measured at one replica
#      taking zero restore points in seventy-two hours.
#   2. CROSS-EVICTION. A retention count applied to the union spreads a count
#      meant for one machine across several, so a busy domain's churn evicts a
#      quiet one's history.
#   3. STAGING THEFT. A sweep of abandoned ".incomplete-" directories running
#      over the shared directory removes a concurrently running sibling's
#      in-flight set -- failing a sync whose data had already landed, and
#      counting that failure toward -reinit-after-failures.
#   4. CROSS-SWEEP. A -reinit rm -rf'ing the whole shared directory destroys
#      every co-located domain's entire history in one command.
#
# The co-located domain is PLANTED rather than replicated. A second real pair
# would race the first, so a failure could be a race rather than the defect --
# and what has to be proved is only that this domain's sync never reads, prunes
# or deletes directories that are not its own, which a planted set establishes
# deterministically. It also plants the one thing a real second pair could not
# conveniently produce: an in-flight staging directory, which is what sub-test 3
# needs and which a live run would only have for the seconds it was copying.
stage_colocated() {
	log "=== Stage 18: two target domains in one directory ==="
	local sc=colocated
	local fo_ok=0

	if [ "$DRY_RUN" = yes ]; then
		bench_sync "$sc" baseline -reinit "-retention=2,0"
		fo_check "$sc" "the sync keeps this domain's restore points in its own subdirectory" 0
		fo_check "$sc" "a co-located domain's point does not satisfy this domain's interval floor" 0
		fo_check "$sc" "pruning leaves a co-located domain's restore points alone" 0
		fo_check "$sc" "pruning still enforces the count on this domain's own points" 0
		fo_check "$sc" "the staging sweep leaves a co-located domain's in-flight set alone" 0
		fo_check "$sc" "the staging sweep leaves the shared directory alone" 0
		fo_check "$sc" "-reinit removes only this domain's restore points" 0
		return 0
	fi

	if [ -z "${TARGET_DISK_PATH:-}" ]; then
		warn "SKIP stage 18: TARGET_DISK_PATH is not set, so there is no shared directory to put two domains' stores in. Set it in $CONF."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP TARGET_DISK_PATH unset"
		return 0
	fi
	stage_needs_target_shutoff "$CSV" "$sc" "stage colocated" || return 0
	reset_pair_state "$sc" || return 0
	require_target_syncable "$sc" || return 0

	local root mine theirs
	root="$(rp_root)"
	mine="$(rp_store_dir)"
	# A name no real domain on a bench target will have, so nothing else in
	# this run can be confused with it -- and a legal domain name, so the
	# encoding is exercised rather than sidestepped.
	theirs="$(rp_store_dir bench-colocated-peer)"

	rp_clear_store
	ssh_host_cmd "$TARGET_HOST" "rm -rf '$theirs'" >/dev/null 2>&1 || true

	# Does the target support restore points at all? Same gate the retention
	# stage uses, and for the same reason: without reflink every copy here
	# would be a full one.
	bench_sync "$sc" baseline -reinit "-retention=3,0"
	if [ "$RUN_RC" != 0 ]; then
		if grep -q "does not support reflink copies" "$RUN_LOG" 2>/dev/null; then
			warn "SKIP stage colocated: $TARGET_DISK_PATH on $TARGET_HOST does not support reflink copies (needs XFS with reflink=1, or btrfs)"
			results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP target filesystem has no reflink support"
			return 0
		fi
		warn "FAIL: the baseline sync this stage is built on did not succeed (see $RUN_LOG)$(bench_sync_hint)"
		results_row "$CSV" "$sc" baseline-result 1 "" "" "" "" "" "FAIL the baseline sync failed"
		return 1
	fi

	# The layout itself, asserted end to end: vmsync must have created exactly
	# the directory this harness computes. That is what pins the shell copy of
	# the domain-name encoding against the engine's, without a second table of
	# cases to keep in step.
	if ssh_host_cmd "$TARGET_HOST" "test -d '$mine'" >/dev/null 2>&1; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the sync keeps this domain's restore points in its own subdirectory" "$fo_ok" \
		"expected $mine on $TARGET_HOST after a sync with -retention, and it is not there. Either restore points are not being kept per target domain, or this harness and vmsync disagree about how a domain name becomes a directory name -- in which case every count in this stage is reading the wrong directory"
	if [ "$fo_ok" != 0 ]; then
		return 1
	fi

	# --- 1. starvation -------------------------------------------------------
	#
	# THE conditions that make this red against a pre-change binary, and they
	# have to be exactly these:
	#
	#   * this domain's own store is EMPTY, so its own floor cannot have been
	#     satisfied by anything of its own;
	#   * the co-located domain has a point dated NOW;
	#   * the interval is NON-ZERO.
	#
	# A floor measured over the shared directory then finds that fresh foreign
	# point, answers "not due", and takes nothing -- count stays 0. A floor
	# measured over this domain's store finds nothing, answers "due", and takes
	# one -- count becomes 1. An interval of 0 would make every sync due under
	# either rule and the sub-test could not tell them apart, which is what the
	# first version of it got wrong.
	rp_clear_store
	local now_ts
	now_ts="$(ssh_host_cmd "$TARGET_HOST" "date +%s" | tr -d '[:space:]')"
	case "$now_ts" in '' | *[!0-9]*) now_ts=2000000000 ;; esac
	rp_plant_point "$theirs" "${now_ts}-vmsync-cpt-000099" "bench01:bench-colocated-peer"

	local before after
	before="$(rp_count "$mine")"
	bench_sync "$sc" not-starved "-retention=3,6h"
	after="$(rp_count "$mine")"
	if [ "${before:-1}" = 0 ] && [ "${after:-0}" = 1 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "a co-located domain's point does not satisfy this domain's interval floor" "$fo_ok" \
		"$mine went from ${before:-0} to ${after:-0} restore points; it must go from 0 to 1. Its own store was emptied first and $theirs holds a point dated now, so a run that took none measured its six-hour floor against the OTHER domain's history. That is how one replica goes for days taking no restore points while a busier co-located one keeps resetting the clock -- with every sync still reporting success"

	# --- 2. cross-eviction ---------------------------------------------------
	#
	# The foreign store gets three points; this domain's retention keeps one. A
	# prune over the shared directory would see four and delete three.
	rp_plant_point "$theirs" "1700000001-vmsync-cpt-000001" "bench01:bench-colocated-peer"
	rp_plant_point "$theirs" "1700000002-vmsync-cpt-000002" "bench01:bench-colocated-peer"
	rp_plant_point "$theirs" "1700000003-vmsync-cpt-000003" "bench01:bench-colocated-peer"
	local theirs_before theirs_after mine_after
	theirs_before="$(rp_count "$theirs")"
	bench_sync "$sc" no-cross-prune "-retention=1,0"
	theirs_after="$(rp_count "$theirs")"
	if [ "$theirs_before" = "$theirs_after" ] && [ "${theirs_after:-0}" -gt 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "pruning leaves a co-located domain's restore points alone" "$fo_ok" \
		"$theirs held ${theirs_before:-0} restore points before a sync of $TARGET_DOMAIN with -retention=1,0 and ${theirs_after:-0} after. A retention count applied to the union of several domains' points means one machine's churn silently deletes another's recovery history"

	# This domain's own prune must still work, or the assertion above would
	# pass on a build that had simply stopped pruning.
	mine_after="$(rp_count "$mine")"
	if [ "$mine_after" = 1 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "pruning still enforces the count on this domain's own points" "$fo_ok" \
		"expected exactly 1 restore point in $mine under -retention=1,0, found ${mine_after:-0}. Without this the check above would pass on a build that had stopped pruning altogether"

	# --- 3. staging theft ----------------------------------------------------
	#
	# An in-flight set in the foreign store, and one left flat in the shared
	# root by a pre-change run. Neither is this domain's to sweep.
	local peer_staging root_staging
	peer_staging="$theirs/.incomplete-1700000009-vmsync-cpt-000009"
	root_staging="$root/.incomplete-1700000008-vmsync-cpt-000008"
	ssh_host_cmd "$TARGET_HOST" "mkdir -p '$peer_staging' '$root_staging'" >/dev/null
	bench_sync "$sc" no-staging-theft "-retention=2,0"
	if ssh_host_cmd "$TARGET_HOST" "test -d '$peer_staging'" >/dev/null 2>&1; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the staging sweep leaves a co-located domain's in-flight set alone" "$fo_ok" \
		"the staging directory planted in $theirs is gone after a sync of $TARGET_DOMAIN. On a real target that set belongs to a run still copying into it: its own rename then fails, so a sync whose data had already landed is reported as a failure -- and that failure counts toward -reinit-after-failures"
	if ssh_host_cmd "$TARGET_HOST" "test -d '$root_staging'" >/dev/null 2>&1; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the staging sweep leaves the shared directory alone" "$fo_ok" \
		"the staging directory planted directly in $root is gone. Nothing may sweep the shared directory: whose interrupted run left an entry there cannot be determined from its name, which is the whole reason restore points are now kept per domain"

	# --- 4. cross-sweep (last: it discards this domain's store) --------------
	local reinit_before reinit_after
	reinit_before="$(rp_count "$theirs")"
	bench_sync "$sc" reinit-scope -reinit -replaced-disk-action=delete "-retention=2,0"
	reinit_after="$(rp_count "$theirs")"
	fo_ok=0
	[ "$reinit_after" = "$reinit_before" ] || fo_ok=1
	fo_check "$sc" "-reinit removes only this domain's restore points" "$fo_ok" \
		"a -reinit of $TARGET_DOMAIN with -replaced-disk-action=delete removed restore points that are not its own: $theirs went from ${reinit_before:-0} to ${reinit_after:-0}. This used to be an rm -rf of $root, which destroyed every co-located replica's entire history in one command while logging that it had removed the replaced replica's"

	ssh_host_cmd "$TARGET_HOST" "rm -rf '$theirs' '$root_staging'" >/dev/null 2>&1 || true
	return 0
}

stage_leftovers() {
	log "=== Stage 19: displaced sets are reported, and reclaimed only when asked ==="
	local sc=leftovers

	if [ "$DRY_RUN" = yes ]; then
		# rename, not the harness's usual delete: this stage is about the files
		# a rename LEAVES, so a dry run printing `delete` would advertise a
		# command line that cannot test what the stage tests. Same reason
		# stage 16 overrides it.
		LO_SAVED_REPLACED_DISK_ACTION="$REPLACED_DISK_ACTION"
		REPLACED_DISK_ACTION=rename
		bench_sync "$sc" baseline
		bench_sync "$sc" rebuild -reinit
		bench_sync "$sc" report
		bench_sync "$sc" under-floor "-reclaim-leftovers-after=1h"
		bench_sync "$sc" too-new "-reclaim-leftovers-after=8760h"
		bench_sync "$sc" reclaim "-reclaim-leftovers-after=24h"
		bench_sync "$sc" incomplete -reinit "-test=$VMSYNC_TEST_DIE_WRITING_BASE"
		bench_sync "$sc" refused -reinit "-reclaim-leftovers-after=24h"
		bench_sync "$sc" reclaim-after-repair "-reclaim-leftovers-after=24h"
		bench_sync "$sc" repaired -reinit
		REPLACED_DISK_ACTION="$LO_SAVED_REPLACED_DISK_ACTION"
		fo_check "$sc" "a rebuild leaves one aside file per disk" 0
		fo_check "$sc" "a run with no duration reports the sets and removes none" 0
		fo_check "$sc" "a duration under the floor is refused at startup" 0
		fo_check "$sc" "a fresh aside is not reclaimed" 0
		fo_check "$sc" "an aside older than the duration is reclaimed" 0
		fo_check "$sc" "a co-located domain's aside is left alone" 0
		fo_check "$sc" "a restore point store moved aside is reclaimed" 0
		fo_check "$sc" "nothing is reclaimed while the replica is marked incomplete" 0
		fo_check "$sc" "the sweep said it was standing down" 0
		fo_check "$sc" "the stand-down does not fail the sync" 0
		fo_check "$sc" "the same sets are reclaimed once the replica is complete" 0
		return 0
	fi

	if [ -z "${TARGET_DISK_PATH:-}" ]; then
		warn "SKIP stage 19: TARGET_DISK_PATH is not set in $CONF. Every path this stage inspects is derived from it, and guessing where the replica's disks live is how a sweep test deletes something else."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP TARGET_DISK_PATH unset"
		return 0
	fi
	stage_needs_target_shutoff "$CSV" "$sc" "stage leftovers" || return 0

	# rename for the whole stage, restored on every exit path below.
	# The sweep in the trap is for the EARLY returns only, and it is safe there
	# for a reason worth stating: both of them -- the rebuild that failed and
	# the aside count that came out wrong -- record their own fo_check before
	# returning, so nothing downstream still needs the files. Everywhere else
	# in this stage a set is the subject of an assertion rather than litter, and
	# there is no `return` at all between the sweep at the start of 19f and the
	# end of the body, so the trap cannot fire in the middle of one.
	#
	# It does not replace the per-replica removal at the end of the body: that
	# one reads the `replicas` list this stage captured, which survives a
	# `repaired` sync that failed, while sweep_replaced_disks re-derives the
	# paths from the target's definition and would find nothing if that sync
	# left it unreadable. The trap is the backstop, not the primary.
	#
	# `|| true` because errexit is live inside a trap body and the dispatcher's
	# `stage_leftovers || stage_rc=$?` does not reach it.
	local saved_action="$REPLACED_DISK_ACTION"
	REPLACED_DISK_ACTION=rename
	# shellcheck disable=SC2064
	trap "REPLACED_DISK_ACTION='$saved_action'; sweep_replaced_disks || true" RETURN

	# Resolved from the target's own definition, never built from the domain
	# name. vmsync names a replica's disks after the SOURCE disk's basename, so
	# a two-disk domain has <domain>-disk0.qcow2 and <domain>-disk1.qcow2 and a
	# "${TARGET_DOMAIN}.qcow2" guess matches no file that has ever existed --
	# which is how this stage reported "no aside files" immediately after a
	# -reinit that had just created two of them, and then skipped its whole
	# remaining body for having nothing to act on. Stage 10 resolves it the
	# same way (disk_source_path); target_disk_paths walks every qcow2 disk.
	local -a replicas=()
	mapfile -t replicas < <(target_disk_paths)

	# Start from a known aside state, because every assertion below counts
	# aside files and an earlier run's sets are indistinguishable from this
	# one's. They are also NEWER than the stamp restamp_asides writes, so they
	# are correctly left alone by the reclaim and then counted as "left
	# behind": on 2026-10-06 this stage removed the 2 files it had aged and
	# reported FAIL over the 4 it had inherited from the previous run.
	#
	# restamp_asides cannot paper over it either -- it renames every aside to
	# ONE stamp with `mv -n`, so with several sets per disk the first wins and
	# the rest keep their own, which is how 2 of 6 ended up aged.
	#
	# sweep_replaced_disks is the helper written for exactly this; stages 16
	# and 17 already use it for the same reason.
	sweep_replaced_disks
	if [ "${#replicas[@]}" -eq 0 ]; then
		warn "SKIP stage 19: could not resolve $TARGET_DOMAIN's disk paths from $TARGET_URI, so there is nothing to count aside files beside."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP no target disk paths"
		return 0
	fi

	# aside_count -> how many aside files sit beside the replica's disks right
	# now, summed over ALL of them.
	#
	# Every assertion below compares against a count taken this same way rather
	# than against 1, so counting all disks needs nothing else changed -- and
	# it is what makes "one aside file per disk" mean what it says. A
	# single-disk count would pass a two-disk domain that displaced only one.
	aside_count() {
		local p total=0 c
		for p in "${replicas[@]}"; do
			c="$(ssh_host_cmd "$TARGET_HOST" "ls -1d '${p}'.vmsync-replaced-* 2>/dev/null | wc -l" 2>/dev/null | tr -d '[:space:]')"
			total=$((total + ${c:-0}))
		done
		printf '%s\n' "$total"
	}

	# restamp_asides STAMP -- give every aside beside every disk the same
	# stamp, so the reaper sees one set old enough (or young enough) to act on.
	# Per disk, for the same reason aside_count is.
	restamp_asides() {
		local stamp="$1" p
		for p in "${replicas[@]}"; do
			ssh_host_cmd "$TARGET_HOST" "for f in '${p}'.vmsync-replaced-*; do [ -e \"\$f\" ] || continue; mv -n \"\$f\" \"\${f%.vmsync-replaced-*}.vmsync-replaced-${stamp}\"; done" >/dev/null 2>&1 || true
		done
	}

	# --- 19a. a rebuild leaves an aside set -----------------------------------
	#
	# Swept first, which is what makes the count below EXACT rather than a
	# lower bound: a set an earlier stage left beside the same disks would
	# satisfy ">= 1" on behalf of a rebuild that displaced nothing. See
	# sweep_replaced_disks' own doc -- this is the call site it names.
	sweep_replaced_disks
	bench_sync "$sc" baseline; bench_sync_ok || { fo_check "$sc" "a rebuild leaves one aside file per disk" 1 "the baseline sync itself failed, see $RUN_LOG$(bench_sync_hint)"; return 0; }
	bench_sync "$sc" rebuild -reinit; bench_sync_ok || { fo_check "$sc" "a rebuild leaves one aside file per disk" 1 "the rebuild failed, see $RUN_LOG"; return 0; }

	local n
	n="$(aside_count)"
	# ONE PER DISK, counted exactly. ">= 1" passed a two-disk domain that
	# displaced one disk -- the precise failure aside_count's own comment says
	# summing over every disk exists to catch, asserted away again by the
	# comparison.
	if [ "${n:-0}" -eq "${#replicas[@]}" ]; then
		fo_check "$sc" "a rebuild leaves one aside file per disk" 0
	else
		fo_check "$sc" "a rebuild leaves one aside file per disk" 1 "found ${n:-0} <disk>.vmsync-replaced-* file(s) beside the ${#replicas[@]} disk(s) of $TARGET_DOMAIN on $TARGET_HOST (${replicas[*]}) after a -reinit with -replaced-disk-action=rename, want one each; the rest of this stage has nothing exact to act on"
		return 0
	fi

	# --- 19b. no duration: reported, not removed ------------------------------
	#
	# The reporting half is the one that matters on an estate that has been
	# running for a year: the files are already there, and until a run said so
	# nothing named them at all.
	# The grep is on the REPORT's own words, not on "displaced sets beside the
	# replica": that phrase is also the opening of the scan-failure warning
	# (leftovers.go, "could not look for displaced sets beside the replica"),
	# so a build that cannot even list the directory printed it, removed
	# nothing, and passed this check twice over.
	bench_sync "$sc" report; bench_sync_ok || warn "the no-duration run exited ${RUN_RC:-0}; the check below still reads its log, but see $RUN_LOG"
	if [ "$(aside_count)" = "$n" ] && grep -q "which nothing removes on its own" "$RUN_LOG" 2>/dev/null; then
		fo_check "$sc" "a run with no duration reports the sets and removes none" 0
	else
		fo_check "$sc" "a run with no duration reports the sets and removes none" 1 "expected $n aside files still present and the report line in $RUN_LOG, found $(aside_count)"
	fi

	# --- 19c. under the floor is refused at startup ---------------------------
	#
	# Refused BEFORE anything is touched, and that is the point: "0h" is what
	# somebody writes meaning "off", and a sweep that obeyed it would delete an
	# aside made minutes earlier.
	# The refusal is identified by its own words, not by a non-zero exit. "The
	# run failed" is satisfied by every ordinary breakage -- a missing bridge
	# helper, a recorded verify_state, the wrong binary -- which made this the
	# one check in the stage that got EASIER to pass the more broken the build
	# was, while asserting nothing about the floor.
	bench_sync "$sc" under-floor "-reclaim-leftovers-after=1h"; bench_sync_ok || true
	if [ "${RUN_RC:-0}" != 0 ] && [ "$(aside_count)" = "$n" ] &&
		grep -q "floor: these files are the documented recovery" "$RUN_LOG" 2>/dev/null; then
		fo_check "$sc" "a duration under the floor is refused at startup" 0
	else
		fo_check "$sc" "a duration under the floor is refused at startup" 1 "the run exited ${RUN_RC:-0}, left $(aside_count) of $n aside files, and $(grep -q 'floor: these files are the documented recovery' "$RUN_LOG" 2>/dev/null && echo 'named the floor' || echo 'never named the floor'); an under-floor duration must stop the run before it acts, and for that reason. See $RUN_LOG"
	fi

	# --- 19d. old enough is the only thing that gets swept -------------------
	#
	# A year's duration against a set made a minute ago, so the age test is the
	# only thing that can keep it.
	# A pure negative needs evidence that the sweep RAN, or it passes on any
	# run refused before reaching it -- which is how the "refused" sub-test
	# below came to report PASS on a run that died 2,000 lines earlier. The
	# summary line is printed only once the age decision has been taken.
	bench_sync "$sc" too-new "-reclaim-leftovers-after=8760h"; bench_sync_ok || warn "the year-duration run exited ${RUN_RC:-0}; see $RUN_LOG"
	if [ "$(aside_count)" = "$n" ] && grep -q "displaced sets after reclaiming" "$RUN_LOG" 2>/dev/null; then
		fo_check "$sc" "a fresh aside is not reclaimed" 0
	else
		fo_check "$sc" "a fresh aside is not reclaimed" 1 "$(aside_count) of $n aside files left after a run whose duration was a year, and $(grep -q 'displaced sets after reclaiming' "$RUN_LOG" 2>/dev/null && echo 'the sweep ran' || echo 'the sweep never reached its age decision -- so nothing surviving proves anything'). See $RUN_LOG"
	fi

	# Age them by rewriting the stamp in the name rather than by touching a
	# clock: the stamp is what vmsync reads, and moving the host's time would
	# invalidate every other timestamp this replica carries.
	local old_stamp=1000000000
	restamp_asides "$old_stamp"

	# A co-located domain's aside, planted beside ours in the same directory.
	# This is the check that a sweep reading the DIRECTORY rather than this
	# domain's disks would fail, and failing it means pointing an operator at
	# another machine's only good copy.
	local theirs="${TARGET_DISK_PATH%/}/not-${TARGET_DOMAIN}.qcow2.vmsync-replaced-${old_stamp}"
	ssh_host_cmd "$TARGET_HOST" "dd if=/dev/zero of='$theirs' bs=1k count=8 2>/dev/null" >/dev/null 2>&1 || true

	# A delta file that a rebuild set aside with its disk: the disk's displaced
	# name, then the delta file's own tail. It is part of that set and as old,
	# so the reclaim below has to take it with the disk. Counted before the
	# reclaim, so that a file that could not be planted does not pass for one
	# that was reclaimed.
	ssh_host_cmd "$TARGET_HOST" "dd if=/dev/zero of='${replicas[0]}.vmsync-replaced-${old_stamp}_vmsync-cpt-bench-planted' bs=1k count=8 2>/dev/null" >/dev/null 2>&1 || true
	local aged
	aged="$(aside_count)"

	bench_sync "$sc" reclaim "-reclaim-leftovers-after=24h"; bench_sync_ok || warn "the reclaiming run exited ${RUN_RC:-0}; see $RUN_LOG"
	if [ "$aged" = "$((n + 1))" ] && [ "$(aside_count)" = 0 ]; then
		fo_check "$sc" "an aside older than the duration is reclaimed" 0
	else
		fo_check "$sc" "an aside older than the duration is reclaimed" 1 "$(aside_count) of $aged aside files older than the duration were left behind. There have to be $((n + 1)) before the reclaim, the $n disk(s) set aside and one delta file planted beside the first under the name a rebuild sets it aside with, and none after: a delta file that stays is one no duration removes; see $RUN_LOG"
	fi
	if ssh_host_cmd "$TARGET_HOST" "test -e '$theirs'" >/dev/null 2>&1; then
		fo_check "$sc" "a co-located domain's aside is left alone" 0
	else
		fo_check "$sc" "a co-located domain's aside is left alone" 1 "$theirs was removed although it belongs to another domain -- the sweep is reading the directory instead of this domain's own disks, so its bytes are charged to the wrong machine and the path it offers as reclaimable is another machine's data"
	fi
	ssh_host_cmd "$TARGET_HOST" "rm -f '$theirs'" >/dev/null 2>&1 || true

	# --- 19e. the store a rebuild moved aside --------------------------------
	#
	# The sub-case no listing can reach: these directories sit BESIDE the
	# per-domain stores, so -list-restore-points cannot see them and the points
	# inside them are outside every store.
	local rp_parent="${TARGET_DISK_PATH%/}/.vmsync-rp"
	bench_sync "$sc" store-baseline "-retention=2,0"; bench_sync_ok || warn "the store baseline exited ${RUN_RC:-0}; see $RUN_LOG"
	bench_sync "$sc" store-rebuild -reinit "-retention=2,0"; bench_sync_ok || warn "the store rebuild exited ${RUN_RC:-0}; see $RUN_LOG"
	local asides
	asides="$(ssh_host_cmd "$TARGET_HOST" "ls -1d '$rp_parent'/.replaced-vm-${TARGET_DOMAIN}-* 2>/dev/null | wc -l" 2>/dev/null | tr -d '[:space:]' || true)"
	if [ "${asides:-0}" -ge 1 ]; then
		# Age it the same way, then sweep.
		ssh_host_cmd "$TARGET_HOST" "for d in '$rp_parent'/.replaced-vm-${TARGET_DOMAIN}-*; do [ -d \"\$d\" ] || continue; mv -n \"\$d\" \"${rp_parent}/.replaced-vm-${TARGET_DOMAIN}-${old_stamp}\"; done" >/dev/null 2>&1 || true
		bench_sync "$sc" store-reclaim "-reclaim-leftovers-after=24h"; bench_sync_ok || warn "the store reclaim exited ${RUN_RC:-0}; see $RUN_LOG"
		local left
		left="$(ssh_host_cmd "$TARGET_HOST" "ls -1d '$rp_parent'/.replaced-vm-${TARGET_DOMAIN}-* 2>/dev/null | wc -l" 2>/dev/null | tr -d '[:space:]' || true)"
		if [ "${left:-1}" = 0 ]; then
			fo_check "$sc" "a restore point store moved aside is reclaimed" 0
		else
			fo_check "$sc" "a restore point store moved aside is reclaimed" 1 "$left aside stores remain under $rp_parent; nothing else in vmsync can name these, so what this sweep leaves is invisible again"
		fi
	else
		# Not a failure of the sweep: this build's -reinit may not have needed
		# to move a store aside (no points existed yet). Recorded rather than
		# passed, because a PASS here would claim the invisible sub-case was
		# tested when nothing was there to test.
		log "   SKIP: -reinit left no aside restore point store to reclaim"
		results_row "$CSV" "$sc" a_restore_point_store_moved_aside_is_reclaimed SKIP "" "" "" "" "" "SKIP no aside store was created"
	fi

	# --- 19f. an incomplete replica is never swept ---------------------------
	#
	# The interlock the feature could not ship without. An interrupted rebuild
	# leaves replica_incomplete AND an aside set, and that set is the complete
	# replica the rebuild replaced -- putting it back over the disks is the
	# documented recovery. A sweep that took it would leave a half-written
	# image whose metadata still reads healthy.
	#
	# DRIVEN BY THE ENGINE'S OWN MARKER, and the measuring run is a -reinit.
	# Both were the other way round before, and both reasons are worth keeping
	# because each wrong choice looks like the obvious one:
	#
	#   - A plain sync cannot be the measuring run. With the marker set it is
	#     refused at the incremental-into-an-incomplete-replica gate, which
	#     sits ~2,000 lines before the sweep. So "nothing was reclaimed" held
	#     because nothing could have been, and the refusal line was missing
	#     because the code that prints it was never reached. That is what this
	#     stage reported on 2026-10-22, and the FAIL was right.
	#   - A hand-written marker is not needed, and is weaker. The sweep reads
	#     the field BEFORE this run arms its own, so on a -reinit the value it
	#     decides on is the one the dead rebuild left. The engine's own marker
	#     drives the real decision and covers that ordering too, which a
	#     hand-armed fixture cannot see at all (runorder_test.go pins the
	#     ordering in source; this is the only place it is exercised).
	#
	# Swept first so the counts are exact: 19e's store-rebuild left a set of
	# its own, and restamp_asides uses `mv -n`, so with two sets present only
	# the first would take the old stamp.
	sweep_replaced_disks
	bench_sync "$sc" incomplete -reinit "-test=$VMSYNC_TEST_DIE_WRITING_BASE"
	# bench_sync_ok, not `if bench_sync ...`: bench_sync always returns 0 (see
	# its own doc comment), so `if bench_sync ...; then warn` fired on EVERY
	# run and reported "exited 0" whatever the run actually did -- it said so
	# for an exit of 137.
	if bench_sync_ok; then
		warn "the injected failure did not take effect: -test=$VMSYNC_TEST_DIE_WRITING_BASE exited 0. Is $VMSYNC_BIN older than the flag?"
	fi

	# The fault exits without unwinding, so vmsync never runs its own
	# abortBackup and the SOURCE keeps an active libvirt pull-backup job. The
	# runs below are about reclaiming, so they must not depend on vmsync
	# clearing that job first.
	#
	# Before aside_count, so a stranded job cannot outlive an early return.
	abort_orphaned_source_backup

	n="$(aside_count)"
	local marker
	marker="$(replica_incomplete "$TARGET_URI" "$TARGET_DOMAIN" 2>/dev/null || true)"
	if [ "${n:-0}" -lt 1 ] || [ -z "$marker" ]; then
		# The fixture is the genuine article or it is nothing. With no
		# hand-written marker in play, a fault that left neither leaves
		# nothing to observe -- recorded rather than passed.
		log "   SKIP: the interrupted rebuild left ${n:-0} aside file(s) and replica_incomplete='${marker}'"
		results_row "$CSV" "$sc" nothing_is_reclaimed_while_the_replica_is_marked_incomplete SKIP "" "" "" "" "" "SKIP the injected failure left no fixture"
		results_row "$CSV" "$sc" the_sweep_said_it_was_standing_down SKIP "" "" "" "" "" "SKIP the injected failure left no fixture"
		results_row "$CSV" "$sc" the_stand_down_does_not_fail_the_sync SKIP "" "" "" "" "" "SKIP the injected failure left no fixture"
		results_row "$CSV" "$sc" the_same_sets_are_reclaimed_once_the_replica_is_complete SKIP "" "" "" "" "" "SKIP the injected failure left no fixture"
	else
		# Age the set the dead rebuild left, and remember its exact paths.
		# Restamping invalidates the aside=<stamp> carried inside the marker,
		# so nothing below may read that correspondence -- stage 16 is where
		# it is asserted, before any restamp.
		restamp_asides "$old_stamp"
		local p aged=()
		for p in "${replicas[@]}"; do aged+=("${p}.vmsync-replaced-${old_stamp}"); done

		bench_sync "$sc" refused -reinit "-reclaim-leftovers-after=24h"
		local rc_refused="${RUN_RC:-0}" log_refused="$RUN_LOG"

		# (1) IDENTITY, never arithmetic. This -reinit sets a fresh set aside
		# of its own, so a count is satisfied by that set standing in for the
		# aged one a marker-ignoring sweep had just deleted: D before, D
		# after. The old check compared counts and would have PASSED exactly
		# the mutant it existed to catch.
		local missing=""
		for p in "${aged[@]}"; do
			if ! ssh_host_cmd "$TARGET_HOST" "test -e '$p'" >/dev/null 2>&1; then
				missing="${missing}${missing:+ }$p"
			fi
		done
		if [ -z "$missing" ]; then
			fo_check "$sc" "nothing is reclaimed while the replica is marked incomplete" 0
		else
			fo_check "$sc" "nothing is reclaimed while the replica is marked incomplete" 1 "gone: $missing -- these ARE the complete replica while replica_incomplete is set, so the sweep has just deleted the recovery it is documented to leave alone. See $log_refused"
		fi

		# (2) STOOD DOWN, as against never swept. Only the sweep prints this,
		# and only after it found something, so the line proves both that it
		# ran and that it saw the sets. This is the check that caught the
		# unreachable fixture, and it stays for that reason.
		if grep -q "REFUSING to reclaim displaced sets" "$log_refused" 2>/dev/null; then
			fo_check "$sc" "the sweep said it was standing down" 0
		else
			fo_check "$sc" "the sweep said it was standing down" 1 "no refusal line in $log_refused, so (1) above cannot be told from a sweep that never ran or that found nothing$(bench_sync_hint)"
		fi

		# (3) and it was a WARNING. Separate from (2) on purpose: one label
		# cannot report both "it did not stand down" and "standing down killed
		# the run", and the old check printed the second label for the first
		# finding.
		fo_check "$sc" "the stand-down does not fail the sync" "$rc_refused" \
			"the run that repaired the replica exited $rc_refused; a sweep standing down must be a warning, not a failure. See $log_refused"

		# (4) THE CONTROL, and what keeps (1) from being a test of nothing:
		# the same files, the same duration, and the marker now cleared by the
		# repairing run above. An INCREMENTAL deliberately -- both arming
		# sites precede the sweep's read of the marker, so a full copy reads
		# no marker of its own but also never has one to clear.
		if [ "$rc_refused" = 0 ]; then
			bench_sync "$sc" reclaim-after-repair "-reclaim-leftovers-after=24h"
			local still=""
			for p in "${aged[@]}"; do
				if ssh_host_cmd "$TARGET_HOST" "test -e '$p'" >/dev/null 2>&1; then
					still="${still}${still:+ }$p"
				fi
			done
			if [ -z "$still" ]; then
				fo_check "$sc" "the same sets are reclaimed once the replica is complete" 0
			else
				fo_check "$sc" "the same sets are reclaimed once the replica is complete" 1 "still present after the replica was repaired: $still -- so (1) passing says nothing about the marker, since these files survive a sweep that ought to take them. See $RUN_LOG"
			fi
		else
			log "   SKIP: the repairing run exited $rc_refused, so the control cannot tell a marker refusal from files this sweep never takes"
			results_row "$CSV" "$sc" the_same_sets_are_reclaimed_once_the_replica_is_complete SKIP "" "" "" "" "" "SKIP the repairing run exited $rc_refused"
		fi
	fi

	# Leave the replica complete and clean, whatever happened above: the next
	# stage inherits this target.
	bench_sync "$sc" repaired -reinit; bench_sync_ok || warn "stage 19 could not leave $TARGET_DOMAIN with a complete replica -- the next stage starts from a replica marked incomplete"
	# Every disk's asides, not just one: this stage creates a set per disk, so
	# a single-path cleanup would leave a full-size copy of every other disk
	# behind for the rest of the run to fill the target's filesystem with.
	local rp
	for rp in "${replicas[@]}"; do
		ssh_host_cmd "$TARGET_HOST" "rm -f '${rp}'.vmsync-replaced-*" >/dev/null 2>&1 || true
	done
	ssh_host_cmd "$TARGET_HOST" "rm -rf '$rp_parent'/.replaced-vm-${TARGET_DOMAIN}-*" >/dev/null 2>&1 || true

	unset -f aside_count restamp_asides
	return 0
}

stage_reinit_order() {
	log "=== Stage 20: a reinit refused for a running target must have destroyed nothing ==="
	local sc=reinit-order
	local fo_ok=0

	if [ "$DRY_RUN" = yes ]; then
		# rename, like stages 16 and 19, and for the reason the real path below
		# gives in full: `delete` would have a reinit whose refusal did not hold
		# remove the replica's disks outright. A dry run printing the harness's
		# usual `delete` would advertise a command line this stage never runs.
		# Nothing is swept here, because a dry run displaces nothing.
		RO_SAVED_REPLACED_DISK_ACTION="$REPLACED_DISK_ACTION"
		REPLACED_DISK_ACTION=rename
		bench_sync "$sc" baseline -reinit
		bench_sync "$sc" running-reinit -reinit
		bench_sync "$sc" running-force-clean -force-clean
		bench_sync "$sc" repaired -reinit
		REPLACED_DISK_ACTION="$RO_SAVED_REPLACED_DISK_ACTION"
		fo_check "$sc" "-reinit over a running target is refused" 0
		fo_check "$sc" "the refused -reinit left the source's checkpoint chain intact" 0
		fo_check "$sc" "the refused -reinit did not arm replica_incomplete" 0
		fo_check "$sc" "-force-clean over a running target is refused" 0
		fo_check "$sc" "the refused -force-clean left the source's checkpoint chain intact" 0
		fo_check "$sc" "the refused -force-clean did not arm replica_incomplete" 0
		fo_check "$sc" "the refused -force-clean left the target domain defined" 0
		return 0
	fi

	# This is the ONE stage that deliberately starts a target domain, so it
	# checks it can put things back before it touches anything.
	if ! domain_exists "$TARGET_URI" "$TARGET_DOMAIN"; then
		warn "SKIP stage 20: $TARGET_DOMAIN does not exist on the target${VIRSH_ERR:+: $VIRSH_ERR}. The whole stage is about what a reinit does while the target is RUNNING, and there is nothing to run."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP target domain absent"
		return 0
	fi
	stage_needs_target_shutoff "$CSV" "$sc" "stage reinit-order" || return 0

	# rename, whatever the harness is configured for, and it is a SAFETY NET
	# rather than something this stage reads. Every assertion below is about a
	# refusal holding; if one does not hold, `delete` would have the reinit
	# remove the replica's disks outright -- destroying both the thing the stage
	# is checking was not destroyed and the fixture every later stage inherits.
	# Under `rename` the same failure leaves them beside the replica, recoverable
	# and visible.
	#
	# The cost is that this stage's two SUCCESSFUL reinits each displace a
	# full-size set per disk, and that is what the sweeps close: one after the
	# baseline, so a set does not sit on the target through a boot and two more
	# reinits, and one on the way out, which is in the trap because the three
	# early returns below all come after the baseline has displaced one.
	#
	# `|| true` on the sweep because errexit is live inside a trap body and the
	# dispatcher's `stage_reinit_order || stage_rc=$?` does not reach it -- one
	# fallible line there would end the whole run before any verdict is written.
	local saved_action="$REPLACED_DISK_ACTION"
	REPLACED_DISK_ACTION=rename
	# shellcheck disable=SC2064
	trap "REPLACED_DISK_ACTION='$saved_action'; sweep_replaced_disks || true" RETURN

	# target_persistence -> sets TARGET_PERSIST to "yes", "no" or "unknown",
	# and TARGET_PERSIST_WHY to virsh's own words when the answer is unknown.
	#
	# SET, NOT PRINTED, and called BARE for that reason: "unknown" is a real
	# answer, so stdout is taken by the value and the reason needs a channel of
	# its own. A global only reaches the caller if the call is not a command
	# substitution -- captured, the subshell discards it, which is what left
	# both of this function's "could not tell" warnings blank.
	#
	# Not domain_exists: dominfo succeeds for a TRANSIENT domain too, which is
	# exactly the state a -force-clean that undefined a running domain leaves
	# behind, and telling those apart is the point of sub-test 20f.
	#
	# Three-valued, because the question is. The previous two-valued form
	#
	#     virsh_uri ... dominfo ... 2>/dev/null | grep -qE '^Persistent:[[:space:]]+yes'
	#
	# folded "the domain is transient" together with "the query did not answer",
	# and `2>/dev/null` threw away the only evidence of which it was. Worse, it
	# put a fallible command on the LEFT of a pipeline under `set -o pipefail`
	# (bench.sh:30): the pipeline's status is the rightmost non-zero one, so a
	# virsh that printed a complete, matching `Persistent:  yes` and only THEN
	# exited non-zero reported "transient" anyway. virsh dominfo is not one RPC
	# -- virDomainIsPersistent, virNodeGetSecurityModel and
	# virDomainGetSecurityLabel are three independently fallible calls -- and
	# 20f reaches this check with the domain deliberately PAUSED, where the
	# security-label read goes to the live qemu process. On 2026-10-06 this
	# reported a domain that `LC_ALL=C virsh dominfo` plainly called
	# `Persistent: yes` as transient, failed 20f, and printed a warning telling
	# the operator the engine had undefined their replica. It had not.
	#
	# `virsh list --persistent` would avoid the label entirely, but dominfo is
	# kept: it answers for one named domain instead of filtering a list, and the
	# fix is to stop making a pipeline's exit status carry the answer. Capture
	# first, then decide on the status and the text separately.
	target_persistence() {
		local out rc
		TARGET_PERSIST=unknown
		TARGET_PERSIST_WHY=""
		out="$(virsh_uri "$TARGET_URI" dominfo "$TARGET_DOMAIN" 2>&1)" && rc=0 || rc=$?
		if [ "$rc" != 0 ]; then
			# Collapsed: this reaches a warn and a results_row note, and
			# results_row strips commas but not newlines.
			TARGET_PERSIST_WHY="$(printf '%s' "$out" | tr -s '[:space:]' ' ')"
			return 0
		fi
		# The Persistent LINE, not a substring of the whole table: dominfo
		# prints a dozen other fields, and a bare *"Persistent:"*"yes"* glob
		# would take a "yes" belonging to any of them. grep runs against a
		# captured string here, so no fallible command is on the left of a
		# pipeline and pipefail has nothing to misreport.
		local line
		line="$(printf '%s\n' "$out" | grep -E '^Persistent:[[:space:]]+' || true)"
		case "$line" in
			"")
				# dominfo exited 0 without the field at all: not a transient
				# domain, an output shape this check does not understand.
				TARGET_PERSIST_WHY="$(printf '%s' "$out" | tr -s '[:space:]' ' ')" ;;
			*yes*) TARGET_PERSIST=yes ;;
			*)     TARGET_PERSIST=no ;;
		esac
	}

	# A baseline so there IS a checkpoint chain to protect and a replica to boot.
	bench_sync "$sc" baseline -reinit; bench_sync_ok || {
		fo_check "$sc" "-reinit over a running target is refused" 1 "the baseline sync itself failed, see $RUN_LOG$(bench_sync_hint)"
		return 0
	}
	# Under the rename above this reinit has just set a full-size copy of every
	# replica disk aside. Swept here rather than only on the way out so it does
	# not sit on the target through the paused boot and the three reinits that
	# follow: at 3x the replica, a long run fills the filesystem and fails some
	# later stage for a cause nobody connects back to this one.
	sweep_replaced_disks

	local cpts_before
	cpts_before="$(vmsync_checkpoint_count "$SOURCE_URI" "$SOURCE_DOMAIN")"
	if [ "${cpts_before:-0}" -lt 1 ]; then
		# Every assertion below compares against this number. Zero would make
		# them all pass without proving anything, which is worse than skipping.
		warn "SKIP stage 20: $SOURCE_DOMAIN carries no vmsync checkpoints after a baseline sync, so \"the chain survived\" cannot be told from \"there was no chain\"."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP no source checkpoint to protect"
		return 0
	fi

	# --- boot the replica, PAUSED --------------------------------------------
	#
	# Paused rather than running, and that is the whole reason this stage is
	# safe to ship. libvirtsync.DomainActive is `state != SHUTOFF`, so a paused
	# domain trips the guard exactly like a running one -- while the guest never
	# executes a single instruction, so it cannot write to the replica or start
	# talking on the network as a second copy of a production machine. qemu does
	# open the images, so the qcow2 headers are touched; the stage rewrites the
	# replica at the end for that reason.
	if ! virsh_uri "$TARGET_URI" start "$TARGET_DOMAIN" --paused >/dev/null 2>&1; then
		warn "SKIP stage 20: could not start $TARGET_DOMAIN in paused mode on the target. A replica's definition comes from its source, so it can name a bridge, a CPU model or a host device that does not exist on the DR host -- which is a legitimate state, not a failure. Nothing was changed."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP target would not start paused"
		return 0
	fi
	log "   started $TARGET_DOMAIN paused on the target; the guest is not executing"

	# From here on the domain MUST be put back, on every path.
	local started_paused=yes
	ro_cleanup() {
		[ "$started_paused" = yes ] || return 0
		started_paused=no
		# Only the definite "no" gets the alarming message. An "unknown" used to
		# land here too and tell the operator their replica had been undefined
		# when it had not, which is a worse outcome than saying nothing: it
		# blames the engine for a question the harness failed to ask.
		local persist
		target_persistence
		persist="$TARGET_PERSIST"
		if [ "$persist" = unknown ]; then
			warn "could not tell whether $TARGET_DOMAIN is still persistent, so nothing is claimed about it${TARGET_PERSIST_WHY:+: $TARGET_PERSIST_WHY}"
		fi
		if [ "$persist" = no ]; then
			# Only reachable when a sub-test below already failed: destroying a
			# transient domain removes it outright. Said out loud, with the way
			# back, because a silent vanishing target is how a bench run gets
			# blamed on the harness.
			warn "$TARGET_DOMAIN is TRANSIENT -- something undefined it while it was running, which is the defect 20f tests for. Destroying it now removes the domain entirely; the final -reinit below defines it again from $SOURCE_DOMAIN."
		fi
		virsh_uri "$TARGET_URI" destroy "$TARGET_DOMAIN" >/dev/null 2>&1 || true
	}

	# ro_assert_nothing_destroyed VERB PHASE -- the three things a refused run
	# must not have done, checked in the order they would have happened.
	ro_assert_nothing_destroyed() {
		local verb="$1" phase="$2"
		local rc="${RUN_RC:-0}"

		if [ "$rc" != 0 ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "$verb over a running target is refused" "$fo_ok" \
			"the run exited $rc; a target whose qemu holds the disks open must never be reinitialised -- the replica ends up an unlinked inode a running guest is still writing to"

		local cpts_after
		cpts_after="$(vmsync_checkpoint_count "$SOURCE_URI" "$SOURCE_DOMAIN")"
		if [ "${cpts_after:-0}" = "$cpts_before" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the refused $verb left the source's checkpoint chain intact" "$fo_ok" \
			"$SOURCE_DOMAIN went from $cpts_before to ${cpts_after:-?} vmsync checkpoints on a run that REFUSED -- the chain is dropped before the running-target check, so forgetting to shut the replica down costs a full recopy of the whole machine"

		local ri
		ri="$(replica_incomplete "$TARGET_URI" "$TARGET_DOMAIN")"
		if [ -z "$ri" ]; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the refused $verb did not arm replica_incomplete" "$fo_ok" \
			"$TARGET_DOMAIN carries replica_incomplete=$ri after a run that refused and touched nothing; that record refuses every later promotion until a sync clears it"

		# Only -force-clean can undefine, so only it is asked.
		if [ "$verb" = "-force-clean" ]; then
			local persist
			target_persistence
			persist="$TARGET_PERSIST"
			if [ "$persist" = unknown ]; then
				# Asserted on nothing rather than guessed. A failed query is
				# not evidence that the engine undefined anything, and
				# recording it as a FAIL is how a harness bug gets reported as
				# an engine regression -- which is exactly what happened on
				# 2026-10-06.
				warn "SKIP 20f: could not determine whether $TARGET_DOMAIN is still persistent${TARGET_PERSIST_WHY:+: $TARGET_PERSIST_WHY}"
				results_row "$CSV" "$sc" the_refused_force_clean_left_the_target_domain_defined SKIP "" "" "" "" "" "SKIP persistence query did not answer"
				[ -n "$phase" ] || true
				return 0
			fi
			if [ "$persist" = yes ]; then fo_ok=0; else fo_ok=1; fi
			fo_check "$sc" "the refused $verb left the target domain defined" "$fo_ok" \
				"$TARGET_DOMAIN is no longer persistent: -force-clean undefined it and only then noticed it was running. DomainExists uses LookupDomainByName, which still finds a RUNNING domain after its definition is gone, so the guard fired one step too late and left the replica as a transient domain with no definition at all"
		fi
		[ -n "$phase" ] || true
	}

	# --- 20a-c. a plain -reinit ----------------------------------------------
	bench_sync "$sc" running-reinit -reinit; bench_sync_ok || true
	ro_assert_nothing_destroyed "-reinit" running-reinit

	# --- 20d-f. and -force-clean, which has one more way to be wrong ---------
	#
	# Separate from the above rather than folded into it: -force-clean reaches
	# the same guard through forceCleanTargetDomain, which runs before it and would
	# undefine the target on the way there if the guard sat any later.
	bench_sync "$sc" running-force-clean -force-clean; bench_sync_ok || true
	ro_assert_nothing_destroyed "-force-clean" running-force-clean

	ro_cleanup

	# Leave the replica clean. qemu opened the images to start the domain, so
	# their headers have been written even though the guest never ran, and the
	# next stage inherits this target.
	bench_sync "$sc" repaired -reinit \
		|| warn "stage 20 could not leave $TARGET_DOMAIN with a freshly written replica; the next stage starts from a replica whose qcow2 headers were touched by a paused boot"

	unset -f target_persistence ro_cleanup ro_assert_nothing_destroyed
	unset TARGET_PERSIST TARGET_PERSIST_WHY
	return 0
}

stage_lock_lease() {
	log "=== Stage 21: a dead driver must not hold the target's lock ==="
	local sc=lock-lease
	local fo_ok=0

	if [ "$DRY_RUN" = yes ]; then
		bench_sync "$sc" baseline -reinit
		log "   (a background sync would be SIGSTOPped here, then the lock watched)"
		fo_check "$sc" "a leased lock is taken when the helper is there" 0
		fo_check "$sc" "a silent driver still holds the lock before the lease is up" 0
		fo_check "$sc" "the target releases a leased lock once the driver goes silent" 0
		fo_check "$sc" "an unleased lock is still held long after the lease" 0
		fo_check "$sc" "-break-target-lock refuses a lock it cannot attribute" 0
		fo_check "$sc" "the resumed driver refuses to commit after losing its lock" 0
		return 0
	fi

	if [ -z "${TARGET_HOST:-}" ]; then
		warn "SKIP stage 21: TARGET_HOST is not set, and every assertion here reads the lock file on the target over ssh."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP TARGET_HOST unset"
		return 0
	fi
	stage_needs_target_shutoff "$CSV" "$sc" "stage lock-lease" || return 0

	local lock_path="/run/vmsync-locks/target-${TARGET_DOMAIN}.lock"
	local lease=10
	# A lease far shorter than the 90 s default, so the stage takes seconds
	# rather than minutes. The number under test is the MECHANISM, not the
	# default: whether B's clock releases the lock at all.
	local grace=$((lease * 3))

	# lock_free -> 0 when nothing holds the lock on the target.
	#
	# flock -n on the same path the engine uses. A read of the file would not do:
	# the lock lives on the open file description, so the only way to ask whether
	# it is held is to try to take it.
	# lock_free -> 0 when nothing holds the target's run lock.
	#
	# `flock -n FILE -c true`, the documented file form, and NOT the fd form
	# this used to attempt:
	#
	#     flock -n 9 9>'$lock_path' -c true
	#
	# flock(1) treats its remaining argument as a file descriptor only when
	# that argument is a number AND no command was given. `-c true` supplies a
	# command, so flock took the file form and read `9` as a FILENAME --
	# locking a file literally called `9` in the remote login directory, which
	# nothing else ever touches and which is therefore always free. The `9>`
	# redirection did open the real lock file, but flock never looked at that
	# descriptor. So this answered "free" on every call, whoever held the lock,
	# and every assertion in this stage that waits for the lock to be taken
	# waited out its whole poll budget and skipped (2026-10-06).
	#
	# The file form locks the path itself, which is the question being asked.
	# It creates the file if absent, exactly as the engine's own lock does, and
	# only ever runs `true` while holding it.
	lock_free() {
		ssh_host_cmd "$TARGET_HOST" "flock -n '$lock_path' -c true" >/dev/null 2>&1
	}

	# start_stalled_sync PATH_TO_HELPER LABEL -> sets STALLED_PID and
	# STALLED_LOG, or returns 1.
	#
	# LABEL keeps the two halves' logs apart. They shared one path, so the
	# unleased attempt overwrote the leased one and the leased half's failure
	# became undiagnosable the moment the stage moved on -- the assertions below
	# still read the right content, because they run before the second attempt
	# starts, but the only surviving artifact was the wrong run's. That cost a
	# whole round trip to the operator to discover.
	#
	# SIGSTOP, not SIGKILL, and that is the whole point of this stage. Killing a
	# process closes its sockets, so the target gets a FIN and releases the lock
	# promptly -- which is the case that always worked. A stopped process holds
	# every socket open and sends nothing, which is exactly what a partitioned or
	# powered-off driver looks like from the target: no heartbeat, and no FIN
	# either. It needs no firewall rule and it is fully reversible.
	start_stalled_sync() {
		local helper="$1" label="${2:-run}"
		STALLED_LOG="$RUN_DIR/logs/${sc}.stalled-${label}.log"
		vmsync_common_args "${IO_DEPTH:-8}"
		# -no-checksum, and without it the unleased half can never set up.
		#
		# This function invokes $VMSYNC_BIN directly rather than through
		# bench_sync, so it does NOT inherit BENCH_SYNC_EXTRA's -compress.
		# bridgeCfg.Enabled() is therefore false, and with neither -compress
		# nor -no-checksum the engine reaches the default: arm of its checksum
		# switch (cmd/vmsync/main.go:3942) and probes the helper with `test -x`.
		# The unleased half passes a deliberately nonexistent helper path --
		# that is the whole point of it -- so the probe fails and the run is
		# REFUSED before it ever reaches the target-side run lock. It exits
		# immediately, never takes the lock, and the poll below reports
		# "could not get a sync to hold the lock and then stall it" as a
		# precondition SKIP: structural, not environmental.
		#
		# Safe for what this stage measures: these runs are SIGSTOPped and then
		# killed, never committed, so the pre-commit integrity check they skip
		# would never have run anyway. Do not remove the flag to "restore
		# checksum coverage" -- it would re-break 21d and 21e.
		# -test=stall-after-lock is what makes this stage possible at all.
		# Without it the run is an ordinary sync: the lock is taken late in the
		# preflight and held only until the run ends, so against a replica
		# whose delta is small the whole thing is over in about two seconds and
		# there is nothing left to SIGSTOP. Each lock_free probe is its own SSH
		# round trip on top of the sleep below, so the poller got roughly two
		# looks -- one before the lock existed, one after the process was gone
		# -- and this stage skipped both halves on every run (2026-10-06). The
		# fault holds the lock and goes silent indefinitely instead, so the
		# window is unbounded and the harness decides when it closes.
		#
		# -debug because 21a greps this log for "holding the target-side run
		# lock under a lease", which vmsync emits at DEBUG level. Without it
		# that assertion can never pass however well the lock behaves.
		local -a args=("${VMSYNC_ARGS[@]}" -bridge-helper-path "$helper" -no-checksum -debug
			-test="$VMSYNC_TEST_STALL_AFTER_LOCK" -remote-lock-lease "${lease}s")
		"$VMSYNC_BIN" "${args[@]}" >"$STALLED_LOG" 2>&1 &
		STALLED_PID=$!

		# Wait for it to actually hold the lock before stopping it; stopping it
		# earlier would prove nothing about a lock it never took.
		local i=0
		while [ $i -lt 120 ]; do
			if ! lock_free; then
				kill -STOP "$STALLED_PID" 2>/dev/null || return 1
				return 0
			fi
			# It may also have exited already, which is a failure to set up.
			kill -0 "$STALLED_PID" 2>/dev/null || return 1
			sleep 0.5
			i=$((i + 1))
		done
		return 1
	}

	cleanup_stalled() {
		[ -n "${STALLED_PID:-}" ] || return 0
		kill -CONT "$STALLED_PID" 2>/dev/null || true
		kill -9 "$STALLED_PID" 2>/dev/null || true
		wait "$STALLED_PID" 2>/dev/null || true
		STALLED_PID=""
	}
	# Armed as well as called on each of the four paths below, because the
	# stalled run now holds the lock FOR EVER rather than finishing on its own
	# in a couple of seconds -- that is the point of -test=stall-after-lock.
	# Left behind, it blocks every later sync of this target and both -promote
	# and -restore, for as long as the process lives. The explicit calls handle
	# the ordinary paths; this catches an assertion that aborts the stage under
	# `set -e`, or an early return added here later. Idempotent: cleanup_stalled
	# returns at once once STALLED_PID is empty.
	#
	# A RETURN trap does not fire on `exit`, so a Ctrl+C taken mid-stall leaves
	# the process running and still holding the lock. The way past that is to
	# end the process itself -- its pid is $STALLED_PID, and
	# `pgrep -af stall-after-lock` finds it on this host afterwards.
	#
	# NOT `vmsync -break-target-lock` on the target, which this very stage
	# asserts will REFUSE a few hundred lines below: a live unleased lock
	# records no holder of its own, and any record it does carry belongs to a
	# previous one, so nothing there can prove the process actually holding the
	# lock has stopped. Breaking it anyway is what would leave two writers on
	# one replica.
	# shellcheck disable=SC2064
	trap 'cleanup_stalled' RETURN

	bench_sync "$sc" baseline -reinit; bench_sync_ok || {
		fo_check "$sc" "a leased lock is taken when the helper is there" 1 "the baseline sync failed, see $RUN_LOG$(bench_sync_hint)"
		return 0
	}

	# --- 21a-c. with the helper: the target's own clock frees the lock --------
	local helper
	helper="$(bridge_helper_path)"
	if ! ssh_host_cmd "$TARGET_HOST" "test -x '$helper'" >/dev/null 2>&1; then
		warn "SKIP stage 21's leased half: no executable $helper on $TARGET_HOST, so there is nothing to hold a lease. This is exactly the configuration the unleased half below tests."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP no bridge helper on target"
	elif ! start_stalled_sync "$helper" leased; then
		warn "SKIP stage 21's leased half: could not get a sync to hold the lock and then stall it. See $STALLED_LOG"
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP could not stall a lock-holding sync"
		cleanup_stalled
	else
		if grep -q "holding the target-side run lock under a lease" "$STALLED_LOG" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "a leased lock is taken when the helper is there" "$fo_ok" \
			"the run did not report a leased lock, so it fell back to the shell and this half tests nothing -- see $STALLED_LOG"

		# Before the lease is up the lock must still be held: a lock that goes
		# early can be handed to a promotion while its driver is still writing.
		if lock_free; then fo_ok=1; else fo_ok=0; fi
		fo_check "$sc" "a silent driver still holds the lock before the lease is up" "$fo_ok" \
			"the lock was already free within a second of the driver going silent, well inside its ${lease}s lease"

		sleep "$grace"
		if lock_free; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the target releases a leased lock once the driver goes silent" "$fo_ok" \
			"the lock on $TARGET_HOST was still held ${grace}s after the driver stopped beating (lease ${lease}s) -- this is CI-10: -promote and -restore there stay blocked until sshd expires the session"

		# --- 21f. and the driver, on resuming, must not write ----------------
		#
		# The other half of the same defect. The lock is gone and may belong to a
		# promotion by now, so the run that lost it must refuse rather than
		# commit into disks that are no longer its own.
		kill -CONT "$STALLED_PID" 2>/dev/null || true
		local i=0
		while kill -0 "$STALLED_PID" 2>/dev/null && [ $i -lt 120 ]; do sleep 0.5; i=$((i + 1)); done
		if grep -qE "can no longer prove it holds the target-side run lock" "$STALLED_LOG" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
		fo_check "$sc" "the resumed driver refuses to commit after losing its lock" "$fo_ok" \
			"the run resumed and said nothing about having lost its lock; if a promotion took that lock, committing into those disks corrupts what the promoted guest has written -- see $STALLED_LOG"
		cleanup_stalled
	fi

	# --- 21d-e. without a usable helper: the lock has no clock --------------
	#
	# Asserted rather than assumed, because the WARNING every such run prints is
	# only worth trusting if the consequence it names is real.
	if ! start_stalled_sync "/nonexistent/vmsync-bridge-helper" unleased; then
		warn "SKIP stage 21's unleased half: could not get a sync to hold the lock and then stall it."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP could not stall an unleased sync"
		cleanup_stalled
	else
		sleep "$grace"
		if lock_free; then fo_ok=1; else fo_ok=0; fi
		fo_check "$sc" "an unleased lock is still held long after the lease" "$fo_ok" \
			"the lock was released without a helper holding a lease, which means something other than this stage's mechanism freed it and the leased half above proves less than it appears to"

		# And the escape refuses. The refusal is the designed answer, not a
		# gap: breaking a lock whose live holder cannot be accounted for is how
		# two writers end up on one replica.
		#
		# Either refusal counts, which is why this matches the refusal LINE
		# rather than one reason's wording. There are two legitimate ones and
		# the engine picks whichever applies:
		#
		#   - "records no holder" -- the lock file is empty, so nothing can be
		#     proven either way. What this check was originally written for.
		#   - "something still holds the lock" -- the file carries a record
		#     whose pid is genuinely gone, but the flock is still held, so the
		#     record describes a PREVIOUS holder. That is the common case here:
		#     the file is never unlinked, and the shell hold writes no stamp of
		#     its own, so it inherits the leased half's record.
		#
		# Matching only the first wording failed the check on 2026-10-06 for a
		# refusal that was not merely correct but better evidenced than the one
		# expected -- the engine had just been taught to verify the lock rather
		# than trust the record.
		local out="" rc=0
		if [ -z "${TARGET_VMSYNC_BIN:-}" ]; then
			log "   SKIP: TARGET_VMSYNC_BIN is not set, so -break-target-lock cannot be run on $TARGET_HOST"
			results_row "$CSV" "$sc" break_target_lock_refuses_a_lock_it_cannot_attribute SKIP "" "" "" "" "" "SKIP TARGET_VMSYNC_BIN unset"
			rc=-1
		else
			# rc from ssh, message from vmsync. Captured separately because
			# the raw capture carries the host's login banner: filtering in
			# the same expression would take the exit status with it.
			local raw=""
			raw="$(ssh_host_cmd "$TARGET_HOST" "'$TARGET_VMSYNC_BIN' -break-target-lock -target-uri qemu:///system -target-domain '$TARGET_DOMAIN'" 2>&1)" && rc=0 || rc=$?
			out="$(vmsync_said "$raw")"
			[ -n "$out" ] || out="$raw"
			# Kept on disk like every other vmsync invocation in this harness.
			# This one lived only in a shell variable, and the assertion below
			# quotes 200 characters of it on failure -- so when it failed on
			# 2026-10-06 the reason was unrecoverable afterwards, and a grep
			# over logs/ for it found nothing because nothing was ever written.
			printf 'exit=%s\n%s\n' "$rc" "$raw" >"$RUN_DIR/logs/${sc}.break-lock.log" 2>/dev/null || true
		fi
		if [ "$rc" = -1 ]; then
			: # already recorded as a skip above
		elif [ "$rc" != 0 ] && printf "%s" "$out" | grep_q "REFUSING to break the target-side run lock"; then
			fo_check "$sc" "-break-target-lock refuses a lock it cannot attribute" 0
		else
			fo_check "$sc" "-break-target-lock refuses a lock it cannot attribute" 1 \
				"it exited $rc saying: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-300) -- full output in $RUN_DIR/logs/${sc}.break-lock.log. A live unleased lock must be refused: it records no holder of its own, and the record it does carry belongs to a previous one, so nothing here can prove the process actually holding the lock is gone. Breaking it leaves two writers on one replica"
		fi
		cleanup_stalled
	fi

	# The stalled runs were killed mid-copy, so leave a complete replica behind.
	bench_sync "$sc" repaired -reinit \
		|| warn "stage 21 could not leave $TARGET_DOMAIN with a complete replica; the next stage starts from a replica a killed sync was part way through"

	# Disarmed BEFORE the unset, and in that order for a reason: the RETURN
	# trap runs after this function's last statement, so unsetting
	# cleanup_stalled first left the trap calling a function that no longer
	# existed -- "bench.sh: line NNNN: cleanup_stalled: command not found" at
	# the end of the stage. Harmless to the results and alarming to read.
	# Called explicitly here so the trap's job is still done on this path.
	cleanup_stalled
	trap - RETURN
	unset -f lock_free start_stalled_sync cleanup_stalled
	return 0
}

# --- shared bitmap and checkpoint helpers ---------------------------------
#
# Used by stage 22 (the REDEFINE probe) and stage 23 (a -reinit that has to
# clear an orphan). They were nested inside stage 22 until stage 23 needed the
# same reading and the same reset, and a second copy of a reader this fiddly is
# a second thing to get wrong.
#
# THE CONTRACT: three globals, set by the stage before it calls anything here.
#
#   PROBE_ACTIVE -- the source disk file to read and, when stopped, edit
#   PROBE_NAME   -- the bitmap and checkpoint name the stage works with
#   PROBE_XML    -- where write_probe_fixture puts the checkpoint description
#
# Globals rather than arguments because every one of these would otherwise take
# the same three, and the stages run one at a time in one shell.
#
# WRITE THE FIXTURE BEFORE CALLING ANY OF THESE. probe_reset asks qemu whether
# the name is free by sending PROBE_XML, so a stage that sets the globals and
# leaves the file for later gets "Failed to open file ... No such file" and
# stands down before it starts -- which is how stage 23's first hardware run
# went.
#
# Messages here name the stage with $sc, which every stage sets as its scenario.
# They said "stage 22" until stage 23 started using them and reported its own
# stand-down under stage 22's name.

# bitmap_json prints the image's info once, whitespace stripped, so every
# reader below works off the same text and they cannot disagree about what
# qemu-img said.
bitmap_json() {
	run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" \
		"qemu-img info -U --output=json -f qcow2 '$PROBE_ACTIVE' 2>&1" 2>&1 | tr -d ' \n'
}

# names_in extracts the bitmap names from the json on stdin.
#
# Two traps, both of which have bitten this stage on hardware.
#
# Scoped to the bitmaps array, because qemu-img also names the protocol
# child ({"name": "file"}): grepping the whole document reported a bitmap
# called "file" that does not exist.
#
# And "flags":[...] is deleted FIRST, because it lives inside each bitmap
# object and the [^]]* below stops at the first closing bracket it meets --
# the flags array's, not the bitmaps array's. Every in-use bitmap carries
# flags, so this failed on exactly the bitmaps that exist: the 2026-10-04
# run read "no bitmap of that name" for two qemu-img had listed, and failed
# a check over it.
names_in() {
	sed 's/"flags":\[[^]]*\]//g' \
		| sed -n 's/.*"bitmaps":\[\([^]]*\)\].*/\1/p' \
		| grep -oE '"name":"[^"]*"' | sed 's/"name":"//; s/"$//'
}
bitmap_names() {
	bitmap_json | names_in
}
bitmap_present() {
	bitmap_names | grep_q -x "$1"
}
cp_listed() {
	virsh_uri "$SOURCE_URI" checkpoint-list "$SOURCE_DOMAIN" --name 2>/dev/null | grep_q -x "$1"
}

# cp_covers_disk NAME -> 0 when checkpoint NAME declares a bitmap for
# $TAMPER_DISK_DEV.
#
# Checked rather than assumed, because a checkpoint covering other disks and
# not this one has no bitmap here to find -- and reading that as "libvirt and
# qemu-img disagree" would invent a finding out of a disk the checkpoint
# never claimed. Elements are split onto their own lines so both attributes
# must appear on the SAME disk, not merely somewhere in the document.
cp_covers_disk() {
	virsh_uri "$SOURCE_URI" checkpoint-dumpxml "$SOURCE_DOMAIN" "$1" 2>/dev/null \
		| tr -d '\n' | tr '<' '\n' | grep '^disk ' \
		| grep -E "name=['\"]$TAMPER_DISK_DEV['\"]" \
		| grep_q -E "checkpoint=['\"]bitmap['\"]"
}

# raw_bitmaps prints every bitmap name qemu-img reports, or says plainly that
# it reported none, so every verdict below has its evidence beside it in the
# log. A probe that only says PASS or FAIL cannot be acted on when the answer
# is surprising, and the answers here are expected to be surprising.
raw_bitmaps() {
	local j n
	j="$(bitmap_json)"
	case "$j" in
	*'"bitmaps"'*)
		n="$(printf '%s' "$j" | names_in | tr '\n' ' ')"
		if [ -n "$n" ]; then
			printf '%s' "$n"
		else
			# An array that parsed to nothing is a parser fault, not an
			# empty image, and saying so is the difference between noticing
			# that and not: this line printed EMPTY for two bitmaps that
			# were there, and an empty evidence line reads like good news.
			printf 'UNPARSED bitmaps array, which is a fault in this stage rather than an answer: %s' \
				"$(printf '%s' "$j" | sed -n 's/.*\("bitmaps":.\{0,200\}\).*/\1/p')"
		fi
		;;
	*'qemu-img:'*)
		# Said apart from "no bitmaps", because they are different answers
		# and bitmap_present cannot tell them apart -- it discards stderr
		# and the exit status, so a read that never ran looks exactly like a
		# clean read of an image with nothing in it.
		printf 'READ FAILED: %s' "$(printf '%s' "$j" | cut -c1-200)"
		;;
	*)
		# Summarised rather than truncated. A modern qemu-img nests the
		# protocol child first, so the first few hundred characters are all
		# file-layer noise -- the hardware run printed exactly that and said
		# nothing about the qcow2 layer. What matters is which format layers
		# it reported and that no bitmaps key appears in any of them.
		printf 'NO bitmaps key in %d bytes of json; format-specific layers: %s' \
			"${#j}" \
			"$(printf '%s' "$j" | grep -oE '"format-specific":\{"type":"[a-z0-9]+"' \
				| sed 's/.*"type":"//; s/"$//' | sort -u | tr '\n' ' ')"
		;;
	esac
}

# write_probe_fixture writes PROBE_XML: the checkpoint description that creates
# PROBE_NAME on the probed disk. Both stages that plant a fixture plant it this
# way, and the live existence oracle below sends the same file, so one writer
# keeps the thing being created and the thing being asked about identical by
# construction.
write_probe_fixture() {
	cat > "$PROBE_XML" <<XML
<domaincheckpoint>
  <name>$PROBE_NAME</name>
  <disks>
    <disk name='$TAMPER_DISK_DEV' checkpoint='bitmap'/>
  </disks>
</domaincheckpoint>
XML
}

# qemu_holds_probe -> 0 when qemu refuses to create $PROBE_NAME because it
# already has a bitmap of that name, 1 when the create is accepted (so it
# did not have one), 2 when the answer is neither.
#
# The existence check that asks the component which actually knows, with the
# domain still running. The two alternatives are both compromised: qemu-img
# reads the file, which can lag what qemu holds, and stopping the domain
# changes the very thing being measured, because closing the image is when a
# persistent bitmap gets written into it. qemu refusing a create for "Bitmap
# already exists" is qemu's own answer about its own list, taken live.
#
# Not read-only: on 1 it has made a checkpoint, which it then deletes the
# normal way -- the same delete the adopt route under test relies on. A
# failure to undo returns 2 and says so loudly, because it would mean the
# probe has just manufactured a fresh orphan.
qemu_holds_probe() {
	local o r
	o="$(virsh_uri "$SOURCE_URI" checkpoint-create "$SOURCE_DOMAIN" --xmlfile "$PROBE_XML" 2>&1)" && r=0 || r=$?
	case "$o" in
	*"Bitmap already exists"*) return 0 ;;
	esac
	if [ "$r" != 0 ]; then
		log "     existence probe inconclusive: checkpoint-create exited $r: $(printf '%s' "$o" | tr '\n' ' ' | cut -c1-160)"
		return 2
	fi
	if virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" --checkpointname "$PROBE_NAME" >/dev/null 2>&1; then
		return 1
	fi
	warn "the existence probe created checkpoint $PROBE_NAME on $SOURCE_DOMAIN and could not delete it again -- that is a NEW orphan, and the stage made it. Clear it as described below."
	return 2
}

# probe_gone -> 0 only when qemu_holds_probe answered that it does NOT hold
# PROBE_NAME. An answer it could not give (2) is not "gone".
#
# Written as a verb of its own because `! qemu_holds_probe` reads like one and
# is not: the oracle has three answers, and negating it folds "the question
# could not be answered" into "the bitmap is gone". Four call sites did that,
# and the direction of the error was the dangerous one -- a cleanup logging
# "qemu accepts the name again" on a question it never got an answer to leaves
# a real orphan behind quietly. Failing the other way is loud and harmless:
# the operator is told to check by hand, which is the right thing to do about
# an unknown anyway.
probe_gone() {
	local held
	qemu_holds_probe && held=0 || held=$?
	[ "$held" = 1 ]
}

# settle_stopped NAME -> 0 when NAME is in the image with the domain shut
# off, 1 when it genuinely is not there, 2 when the question was not asked
# (the operator has not allowed stopping this domain, or it would not stop).
#
# The last resort on a host where qemu-img reports no bitmaps at all while
# qemu holds the image: with the domain down the file is readable, so
# "invisible or absent" has an answer. It stops and restarts a source, which
# is a real intervention, so it happens only on PROBE_MAY_STOP_SOURCE=yes --
# and then twice, once to confirm the orphan and once to confirm it went.
settle_stopped() {
	if [ "${PROBE_MAY_STOP_SOURCE:-no}" != yes ]; then
		return 2
	fi
	log "   PROBE_MAY_STOP_SOURCE=yes: shutting $SOURCE_DOMAIN down to read $PROBE_ACTIVE directly"
	# graceful_shutdown rather than a shutdown and a poll: libvirt does not
	# retry an ACPI request a guest was not ready for, and a hand-rolled
	# poll therefore watches a healthy VM for the whole timeout. It reports
	# shutoff, not "shut off" -- dom_state strips whitespace, so comparing
	# against the spelling virsh prints never matches.
	local found=1 state
	if graceful_shutdown "$SOURCE_URI" "$SOURCE_DOMAIN" 180 "source $SOURCE_DOMAIN"; then
		log "     qemu-img bitmaps with the domain SHUT OFF: $(raw_bitmaps)"
		bitmap_present "$1" && found=0
	else
		warn "$SOURCE_DOMAIN did not shut down within 180s (${SHUTDOWN_ATTEMPTS:-?} request(s) sent), so $PROBE_ACTIVE could not be read directly"
		found=2
	fi
	# Attempted whatever the shutdown did, because this function asked a
	# running source to stop and owns getting it back. Starting a domain
	# that is already up fails harmlessly; leaving a source down does not.
	state="$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)"
	if [ "$state" != running ]; then
		virsh_uri "$SOURCE_URI" start "$SOURCE_DOMAIN" >/dev/null 2>&1 || \
			warn "could not restart $SOURCE_DOMAIN (state=$state) -- start it by hand ('virsh -c $SOURCE_URI start $SOURCE_DOMAIN')"
	fi
	return "$found"
}

# sweep_offline NAMES -> 0 once every name is gone from the image, verified
# with the domain SHUT OFF and the domain running again afterwards.
#
# The shutdown is load-bearing twice over: it releases the write lock
# qemu-img needs, and it is also when a bitmap qemu was holding but had not
# written reaches the image at all -- so a name invisible before the stop
# becomes both visible and removable after it.
#
# The verification read happens while the domain is still off, because that
# is the only read in this stage nothing else holds the image during. The
# domain is started again on every path out, including the failing ones.
sweep_offline() {
	local names="$1" b out rc i left
	if [ "${PROBE_MAY_STOP_SOURCE:-no}" != yes ]; then
		warn "SKIP $sc: ${names}must come out of $PROBE_ACTIVE and qemu holds the image, so nothing can remove them while $SOURCE_DOMAIN runs. Re-run with PROBE_MAY_STOP_SOURCE=yes to have this stage stop the domain and sweep them, or do it by hand: 'virsh -c $SOURCE_URI shutdown $SOURCE_DOMAIN', then 'qemu-img bitmap --remove -f qcow2 $PROBE_ACTIVE <name>' for each of ${names}then start it again."
		return 1
	fi
	log "   PROBE_MAY_STOP_SOURCE=yes: stopping $SOURCE_DOMAIN to sweep $names"
	if ! graceful_shutdown "$SOURCE_URI" "$SOURCE_DOMAIN" 180 "source $SOURCE_DOMAIN"; then
		warn "SKIP $sc: $SOURCE_DOMAIN did not shut down within 180s, so ${names}could not be removed"
		virsh_uri "$SOURCE_URI" start "$SOURCE_DOMAIN" >/dev/null 2>&1 || true
		return 1
	fi
	log "     bitmaps with the domain SHUT OFF, before the sweep: $(raw_bitmaps)"
	for b in $names; do
		out="$(run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "qemu-img bitmap --remove -f qcow2 '$PROBE_ACTIVE' '$b' 2>&1" 2>&1)" && rc=0 || rc=$?
		[ "$rc" = 0 ] || warn "   could not remove bitmap $b from $PROBE_ACTIVE: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-160)"
	done
	log "     bitmaps with the domain SHUT OFF, after the sweep: $(raw_bitmaps)"
	left="$(bitmap_names | grep '^vmsync-cpt' | tr '\n' ' ' || true)"

	virsh_uri "$SOURCE_URI" start "$SOURCE_DOMAIN" >/dev/null 2>&1 || true
	i=0
	while [ "$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)" != running ] && [ "$i" -lt 120 ]; do
		sleep 1
		i=$((i + 1))
	done
	if [ "$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)" != running ]; then
		warn "SKIP $sc: $SOURCE_DOMAIN did not come back up after the sweep -- start it by hand ('virsh -c $SOURCE_URI start $SOURCE_DOMAIN'). The whole question this stage asks is what can be done while qemu holds the image, so there is nothing to ask of a stopped domain."
		return 1
	fi
	if [ -n "$left" ]; then
		warn "SKIP $sc: the sweep did not clear ${left}from $PROBE_ACTIVE, read with $SOURCE_DOMAIN shut off. Remove them by hand ('qemu-img bitmap --remove -f qcow2 $PROBE_ACTIVE <name>') before re-running."
		return 1
	fi
	return 0
}

probe_reset() {
	local cps c left
	cps="$(virsh_uri "$SOURCE_URI" checkpoint-list "$SOURCE_DOMAIN" --name 2>/dev/null | grep -v '^$' | tr '\n' ' ' || true)"
	if [ -n "$cps" ]; then
		warn "$sc is clearing $SOURCE_DOMAIN's checkpoints to start from a known state: ${cps}-- the next sync for this pair will be a FULL one"
		for c in $cps; do
			case "$c" in
			vmsync-cpt*) ;;
			*) warn "   $c is not a vmsync checkpoint and this stage is removing it anyway" ;;
			esac
			# Normal delete first, so qemu takes the bitmap with it. The
			# --metadata fallback leaves an orphan, which is what the sweep
			# below is for.
			if ! virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" --checkpointname "$c" >/dev/null 2>&1; then
				log "   normal delete of $c was refused; dropping its metadata and leaving its bitmap to the sweep"
				virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" --checkpointname "$c" --metadata >/dev/null 2>&1 || true
			fi
		done
	fi

	left="$(bitmap_names | grep '^vmsync-cpt' | tr '\n' ' ' || true)"
	if [ -n "$left" ]; then
		log "   vmsync bitmaps still in $PROBE_ACTIVE after clearing the checkpoints: $left"
		sweep_offline "$left" || return 1
	fi

	# And then ask qemu, because the read above cannot answer on its own.
	#
	# A bitmap made during this qemu's life need not be in the image yet, so
	# a leftover can be invisible to the file read and the reset would
	# announce a clean start it has not got -- which is precisely how two
	# hardware runs went: "clean", then checkpoint-create refused for
	# "Bitmap already exists". qemu's own answer is what decides whether the
	# probe name is free. At most one sweep, then it is asked again: a name
	# still held after a sweep is not a starting point to build on.
	local attempt=0 held
	while :; do
		qemu_holds_probe && held=0 || held=$?
		case "$held" in
		1) break ;;
		0)
			if [ "$attempt" != 0 ]; then
				warn "SKIP $sc: qemu still holds a bitmap named $PROBE_NAME after the sweep, so this run has no clean starting point"
				return 1
			fi
			attempt=1
			log "   qemu holds a bitmap named $PROBE_NAME that $PROBE_ACTIVE does not show; stopping the domain is what puts it in the image, which is what makes it removable"
			sweep_offline "$PROBE_NAME " || return 1
			;;
		*)
			warn "SKIP $sc: could not establish whether qemu holds a bitmap named $PROBE_NAME, so this run has no known starting point"
			return 1
			;;
		esac
	done

	# Asserted, not assumed. Everything below reads "there was nothing of
	# this name beforehand" into its verdicts, so a reset that half worked
	# would turn each of them into a guess.
	cps="$(virsh_uri "$SOURCE_URI" checkpoint-list "$SOURCE_DOMAIN" --name 2>/dev/null | grep -v '^$' | tr '\n' ' ' || true)"
	left="$(bitmap_names | grep '^vmsync-cpt' | tr '\n' ' ' || true)"
	if [ -z "$cps" ] && [ -n "$left" ]; then
		# The oracle above asks qemu whether the name is free by creating a
		# checkpoint and deleting it again. On a host where a normal delete
		# does NOT take the bitmap with it, that answer costs a bitmap --
		# the check leaves behind exactly the thing it was checking for. One
		# sweep, then the assertion stands or the stage does not run.
		log "   a bitmap is in $PROBE_ACTIVE that no checkpoint accounts for: $left -- the free-name check leaves one on a host whose deletes do not remove them"
		sweep_offline "$left" || return 1
		left="$(bitmap_names | grep '^vmsync-cpt' | tr '\n' ' ' || true)"
	fi
	if [ -n "$cps" ] || [ -n "$left" ]; then
		warn "SKIP $sc: could not reach a clean starting point on $SOURCE_DOMAIN -- checkpoints: ${cps:-none}, vmsync bitmaps: ${left:-none}"
		return 1
	fi
	log "   clean starting point: no checkpoints on $SOURCE_DOMAIN, no vmsync bitmaps in $PROBE_ACTIVE, and qemu accepts the name $PROBE_NAME"
	return 0
}

# adopt_and_delete -> 0 once qemu no longer holds PROBE_NAME.
#
# The route stage 22 proved on hardware: give libvirt back a checkpoint that
# names the existing bitmap, then delete that checkpoint the ordinary way so
# qemu removes the bitmap through its own path. Shape 2 -- name, creationTime
# and the disk that carries it -- because that is the shape libvirt took, and
# creationTime is required (a redefine without it is refused) while its value
# is checked against nothing.
#
# This is how a stage cleans up after itself on a RUNNING source. Before it
# there was nothing to do but leave the orphan and print a recipe.
adopt_and_delete() {
	local x="$PROBE_XML.adopt"
	cat > "$x" <<XML
<domaincheckpoint>
  <name>$PROBE_NAME</name>
  <creationTime>$(date +%s)</creationTime>
  <disks>
    <disk name='$TAMPER_DISK_DEV' checkpoint='bitmap' bitmap='$PROBE_NAME'/>
  </disks>
</domaincheckpoint>
XML
	virsh_uri "$SOURCE_URI" checkpoint-create "$SOURCE_DOMAIN" --xmlfile "$x" --redefine >/dev/null 2>&1 || return 1
	virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" --checkpointname "$PROBE_NAME" >/dev/null 2>&1 || return 1
	return 0
}

# plant_orphan -> 0 once PROBE_NAME is a bitmap qemu holds that no libvirt
# checkpoint accounts for. The orphan factory both planting stages use, and
# the one stage 22 proved can be undone again on a running domain: create a
# checkpoint, then drop libvirt's record of it and leave the bitmap.
#
# Through libvirt rather than qemu-img because vmsync checkpoints EVERY qcow2
# disk it manages, so a real orphan is on all of them. A hand-made bitmap on
# one disk would leave the adopt-then-delete cleanup claiming a bitmap the
# other disks do not carry, and the stage would report a failure that exists
# only in its own fixture.
#
# ONE create, and its refusal is read rather than a question asked first.
# Both stages used to ask qemu_holds_probe before creating -- but that oracle
# answers "the name is free" by creating a checkpoint and deleting it again,
# and on a host whose normal delete does NOT take the bitmap with it (the case
# probe_reset describes in full) the question manufactures the very bitmap it
# was asking about, after which the real create is refused for "Bitmap already
# exists". Creating first and reading what comes back distinguishes the two
# without touching the source twice, and the remaining qemu_holds_probe call
# below expects the name to be HELD, which is the answer it gives read-only.
#
# On failure: 1, with a one-line verdict in PLANT_VERDICT for the results row
# and the whole reason in PLANT_REASON for the log. Six outcomes, not one:
# both stages recorded all of these as "no orphan was produced", which names a
# host behaviour, and a stage that stood down for any other reason sent the
# reader to the wrong component. A probe that could not ANSWER is the sharpest
# case -- it is not a host that produces no orphans.
plant_orphan() {
	PLANT_VERDICT=""
	PLANT_REASON=""
	local out rc held
	if cp_listed "$PROBE_NAME"; then
		PLANT_VERDICT="name was already a checkpoint"
		PLANT_REASON="$SOURCE_DOMAIN already has a checkpoint called $PROBE_NAME, which this stage has not planted yet -- so everything below would be describing a record it did not make. probe_reset clears the chain for exactly this reason; a stage that does not call it stands down rather than adopt a stranger's checkpoint."
		return 1
	fi
	out="$(virsh_uri "$SOURCE_URI" checkpoint-create "$SOURCE_DOMAIN" --xmlfile "$PROBE_XML" 2>&1)" && rc=0 || rc=$?
	if [ "$rc" != 0 ] || ! cp_listed "$PROBE_NAME"; then
		case "$out" in
		*"Bitmap already exists"*)
			PLANT_VERDICT="name was already an orphan"
			PLANT_REASON="qemu already holds a bitmap called $PROBE_NAME while libvirt lists no checkpoint for it -- an orphan an earlier run left behind, not one this run made. Carrying on would test a leftover of unknown age and attribute it to this run. Clear it the way the cleanup message of the run that left it describes, then re-run."
			;;
		*)
			PLANT_VERDICT="plant refused by libvirt"
			PLANT_REASON="libvirt would not create a checkpoint called $PROBE_NAME on $SOURCE_DOMAIN from $PROBE_XML (exit $rc): $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200). Nothing below has a fixture to work with. That command is reproducible by hand: virsh -c $SOURCE_URI checkpoint-create $SOURCE_DOMAIN --xmlfile $PROBE_XML"
			;;
		esac
		return 1
	fi

	# And now the defect: libvirt's record goes, the bitmap stays.
	virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" --checkpointname "$PROBE_NAME" --metadata >/dev/null 2>&1 || true
	if cp_listed "$PROBE_NAME"; then
		PLANT_VERDICT="metadata delete did not take"
		PLANT_REASON="the metadata-only delete of $PROBE_NAME was refused or ignored, so it is still a live checkpoint rather than an orphan. A stage carrying on from here would be testing a healthy chain and calling it a leak."
		return 1
	fi

	# Asked of qemu, not of the image: qemu-img reads the file, which can lag
	# what qemu holds, and a bitmap made during this qemu's life need not be in
	# the file at all.
	qemu_holds_probe && held=0 || held=$?
	case "$held" in
	0) return 0 ;;
	1)
		PLANT_VERDICT="host produces no orphan"
		PLANT_REASON="after dropping its metadata qemu no longer holds $PROBE_NAME either, so on this host a metadata-only delete takes the bitmap with it and the leftover this stage is about cannot be produced here. A finding about the host rather than a failure, and stage 22 reports it in more detail."
		return 1
		;;
	*)
		PLANT_VERDICT="existence probe inconclusive"
		PLANT_REASON="libvirt's record of $PROBE_NAME is gone, but the live existence probe could not say whether qemu still holds the bitmap, so this run cannot tell an orphan from a delete that took it. Deliberately NOT recorded as 'no orphan': a question that was not answered is not an answer, and reading it as one would report a host behaviour this run never observed."
		return 1
		;;
	esac
}


# log_state LABEL prints what libvirt and qemu-img each say right now.
#
# Two read-only facts, side by side, at every point a stage changes something:
# the checkpoint list and the bitmaps in the image. Deliberately NOT the live
# oracle, which creates and deletes a checkpoint to answer -- evidence lines
# must not alter what they are describing.
#
# Stage 22 prints these inline at each of its own steps and predates this
# helper; stage 23 had almost none of it, which left its one interesting result
# buried among the vmsync command lines.
log_state() {
	# PROBE_ACTIVE is the probe stages' own context -- the source's active
	# image path, set by stages 22, 23, 26 and 27. A caller without it used to
	# end the run on an unbound variable under `set -u`, with the message
	# swallowed wherever the call site redirected stderr: a silent exit 1 from
	# an evidence line. Said rather than fatal, because evidence is not the
	# assertion and losing it must not lose the stage.
	if [ -z "${PROBE_ACTIVE:-}" ]; then
		warn "log_state was called without PROBE_ACTIVE set, so it has no image to read bitmaps from: it prints a bitmap probe's evidence and only the probe stages have that context. Use log for anything else. Label was: $1"
		return 0
	fi
	log "   EVIDENCE $1:"
	log "     virsh checkpoint-list --name: $(virsh_uri "$SOURCE_URI" checkpoint-list "$SOURCE_DOMAIN" --name 2>&1 | grep -v '^$' | tr '\n' ' ' || true)"
	log "     qemu-img bitmaps in $PROBE_ACTIVE: $(raw_bitmaps)"
}


stage_redefine_probe() {
	log "=== Stage 22: PROBE -- can libvirt remove an orphaned bitmap on a LIVE domain? ==="
	local sc=redefine-probe
	local fo_ok=0

	# A PROBE, not a test of vmsync. vmsync does not implement any of this yet;
	# the stage asks libvirt and qemu directly whether it CAN be implemented, so
	# the answer decides a design rather than grading one. Every check therefore
	# reports what happened even when it is not what was hoped for.
	#
	# The question: -reinit cannot clear a vmsync-cpt-* bitmap that libvirt has no
	# checkpoint for while the source is running, because qemu holds the image and
	# qemu-img cannot write it. The proposed way out is to ADOPT the orphan --
	# redefine checkpoint metadata naming the existing bitmap, then delete that
	# checkpoint normally so qemu removes the bitmap through its own path. Whether
	# libvirt accepts a redefine whose XML vmsync built by hand, and whether the
	# delete then actually takes the bitmap away, is unverifiable without hardware.
	#
	# Every step prints what libvirt and qemu-img said before any verdict is
	# derived from it, and a check whose evidence is unreadable on this host is
	# recorded SKIP rather than passed. The first run of this stage reported only
	# "the fixture did not appear", which named neither of the two very different
	# causes; the discriminator below ("visible in the live image") is what tells
	# them apart, and is a finding in its own right -- vmsync's orphan audit
	# reads bitmaps the same way, so a no there means the audit is blind exactly
	# where it is needed.

	if [ "$DRY_RUN" = yes ]; then
		log "   (would plant an orphan bitmap on $SOURCE_DOMAIN and try to adopt it)"
		fo_check "$sc" "qemu-img cannot write a live image" 0
		fo_check "$sc" "qemu-img reports the bitmap of a checkpoint libvirt lists" 0
		fo_check "$sc" "a checkpoint's bitmap is visible in the live image" 0
		fo_check "$sc" "a metadata-only delete leaves the bitmap behind" 0
		fo_check "$sc" "redefine from libvirt's own dumped xml is accepted" 0
		fo_check "$sc" "redefine from a hand-built xml is accepted" 0
		fo_check "$sc" "deleting the adopted checkpoint removes the bitmap" 0
		fo_check "$sc" "the same works while the domain is paused" 0
		return 0
	fi

	if [ -z "${SOURCE_HOST:-}" ] || [ -z "${TAMPER_DISK_DEV:-}" ]; then
		warn "SKIP stage 22: needs SOURCE_HOST and TAMPER_DISK_DEV in $CONF -- it inspects the source's own image file."
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP SOURCE_HOST/TAMPER_DISK_DEV unset"
		return 0
	fi
	if [ "$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN")" != "running" ]; then
		warn "SKIP stage 22: $SOURCE_DOMAIN is not running, and the whole question is what can be done while qemu holds the image. Start it and re-run."
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP source not running"
		return 0
	fi

	local active
	active="$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$TAMPER_DISK_DEV")" || true
	if [ -z "$active" ]; then
		warn "SKIP stage 22: could not resolve $SOURCE_DOMAIN's active path for dev='$TAMPER_DISK_DEV'."
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP source disk path unresolved"
		return 0
	fi
	log "   probing against $SOURCE_DOMAIN dev=$TAMPER_DISK_DEV path=$active on $SOURCE_HOST"

	# A name that satisfies vmsync's own IsManagedCheckpointName prefix test, so
	# the probe exercises the same classification the engine would -- but far
	# outside the range a real chain counts into, so it cannot be mistaken for
	# one and is obvious in any leftover state.
	local probe=vmsync-cpt-099001

	# The helpers' contract (see probe_helpers.sh): the disk to read, the name
	# to work with, and the fixture that creates it.
	PROBE_ACTIVE="$active"
	PROBE_NAME="$probe"
	PROBE_XML="$RUN_DIR/${sc}.checkpoint.xml"
	write_probe_fixture
	# Evidence before anything is decided or changed, so a surprising verdict has
	# its grounds beside it in the log.
	local pre_list
	pre_list="$(virsh_uri "$SOURCE_URI" checkpoint-list "$SOURCE_DOMAIN" --name 2>/dev/null | grep -v '^$' | tr '\n' ' ' || true)"
	log "   EVIDENCE before planting anything:"
	log "     virsh checkpoint-list --name: ${pre_list:-(none)}"
	log "     qemu-img bitmaps in the LIVE image: $(raw_bitmaps)"

	# The cleanest measurement in the stage, and it needs no fixture at all.
	#
	# A checkpoint libvirt lists HAS a bitmap -- that is what a checkpoint is on
	# disk -- so when libvirt names one and qemu-img reports no bitmap of that
	# name, the two disagree about a bitmap nobody has tampered with.
	#
	# Both answers have been seen on the same host. 2026-10-02: libvirt listed
	# vmsync-cpt-000001, created an hour and a half earlier, and qemu-img
	# reported no bitmaps at all. 2026-10-04, after that domain had been
	# restarted: qemu-img reported it, flagged in-use. So the disagreement is
	# not permanent blindness, it is a bitmap that has not reached the file yet,
	# and the run that measures it has to say which of the two it saw.
	if [ -n "$pre_list" ]; then
		log "   note: $SOURCE_DOMAIN already carries a vmsync checkpoint chain (${pre_list}), so this stage is probing alongside live replication state"
		local listed missing= covered=
		for listed in $pre_list; do
			cp_covers_disk "$listed" || continue
			covered="${covered}${listed} "
			bitmap_present "$listed" || missing="${missing}${listed} "
		done
		if [ -z "$covered" ]; then
			log "   no listed checkpoint declares a bitmap for $TAMPER_DISK_DEV, so there is nothing to cross-check on this disk"
			results_row "$CSV" "$sc" "qemu-img_reports_the_bitmap_of_a_checkpoint_libvirt_lists" SKIP "" "" "" "" "" "SKIP no listed checkpoint covers this disk"
		elif [ -z "$missing" ]; then
			fo_check "$sc" "qemu-img reports the bitmap of a checkpoint libvirt lists" 0
		else
			# The same measurement as the one after the create below, on a
			# chain that was already here, and graded the same way: reported,
			# not failed. See that one for why.
			warn "FINDING: libvirt lists checkpoint(s) ${missing}covering $TAMPER_DISK_DEV on $SOURCE_DOMAIN and qemu-img reports no bitmap of those names in $active. A checkpoint IS a bitmap, so these are not orphans and nothing has tampered with them -- their bitmaps have not reached the image yet, and a restart of this domain is what puts them there. That is the read vmsync's orphan audit is built on (disk.BitmapNames over qemu-img info --force-share, cmd/vmsync/bitmaps.go), so until this domain restarts that audit cannot see an orphan made during this qemu's life."
			results_row "$CSV" "$sc" "qemu-img_reports_the_bitmap_of_a_checkpoint_libvirt_lists" SKIP "" "" "" "" "" "SKIP measured: not in the image yet"
		fi
	fi

	# probe_reset makes the starting point rather than hoping for one. Returns 0
	# when the domain is left with no checkpoints and no vmsync-named bitmaps.
	#
	# The stage used to stand down on whatever it found, which made it useless
	# exactly when it was needed most: its own previous run leaves an orphan
	# behind, so every run after the first refused to start. A probe that cannot
	# establish its own preconditions is not a probe, and "remove it by hand
	# first" is the stage asking the operator to do its job.
	#
	# DESTRUCTIVE, deliberately: it removes the pair's whole checkpoint chain,
	# so the next sync for this pair is a FULL one. That is the price of a known
	# starting point, and this stage is documented for disposable test pairs.
	# Removing a leftover BITMAP needs the domain stopped, so that half stays
	# behind PROBE_MAY_STOP_SOURCE and the stage stands down without it rather
	# than starting from a state it cannot describe.

	if ! probe_reset; then
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP no clean starting point"
		return 0
	fi

	probe_cleanup() {
		virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" --checkpointname "$probe" >/dev/null 2>&1 \
			|| virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" --checkpointname "$probe" --metadata >/dev/null 2>&1 || true
		if bitmap_present "$probe"; then
			# Said loudly, because this is the state the whole feature exists to
			# prevent and the stage has just manufactured one.
			warn "stage 22 LEFT $probe IN $active on $SOURCE_HOST. Nothing here can remove it while the domain runs -- that is the finding. To clear it: shut $SOURCE_DOMAIN down, then 'qemu-img bitmap --remove -f qcow2 $active $probe'. Until then a -reinit of this pair will refuse, naming this bitmap."
			results_row "$CSV" "$sc" cleanup 1 "" "" "" "" "" "FAIL left $probe behind"
		elif [ "${visible_live:-}" = no ]; then
			# The image cannot answer for a bitmap made during this qemu's
			# life, so qemu is asked instead. This used to be a bare "cannot
			# confirm", which was the honest answer only while the stage had no
			# way to ask -- and it left the operator to check by hand after
			# every run, including the ones that cleaned up perfectly.
			local held
			qemu_holds_probe && held=0 || held=$?
			case "$held" in
			1) ;;
			0)
				warn "stage 22 LEFT $probe ON $SOURCE_DOMAIN: qemu still holds that bitmap, though $active does not show it. Nothing can remove it while the domain runs -- that is the finding. To clear it: shut $SOURCE_DOMAIN down (which is also what puts it in the image), then 'qemu-img bitmap --remove -f qcow2 $active $probe'."
				results_row "$CSV" "$sc" cleanup 1 "" "" "" "" "" "FAIL left $probe behind"
				;;
			*)
				warn "stage 22 could not establish whether it left $probe behind on $SOURCE_DOMAIN: neither $active nor qemu gave a usable answer. Check with the domain shut off ('qemu-img info --output=json -f qcow2 $active')."
				results_row "$CSV" "$sc" cleanup SKIP "" "" "" "" "" "SKIP cleanup unverifiable"
				;;
			esac
		fi
	}

	# --- P1. can qemu-img write a live image at all? ------------------------
	#
	# The constraint the design is built on. If this SUCCEEDS the simplest fix is
	# available after all and the rest of the probe is moot, so it is worth
	# knowing either way.
	local out rc
	out="$(run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "qemu-img bitmap --add -f qcow2 '$active' vmsync-probe-writelock 2>&1" 2>&1)" && rc=0 || rc=$?
	if [ "$rc" != 0 ]; then
		fo_check "$sc" "qemu-img cannot write a live image" 0
		log "   qemu-img refused as expected: $(printf '%s' "$out" | head -1 | cut -c1-120)"
	else
		fo_check "$sc" "qemu-img cannot write a live image" 1 \
			"qemu-img ADDED a bitmap to an image a running qemu holds open. That contradicts the premise of the whole design -- it means the image lock is not being taken, which is itself worth investigating before relying on either route"
		run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "qemu-img bitmap --remove -f qcow2 '$active' vmsync-probe-writelock" >/dev/null 2>&1 || \
			warn "could not remove the probe bitmap vmsync-probe-writelock from $active -- remove it by hand"
	fi

	# --- P2. manufacture an orphan the way reality does ---------------------
	#
	# create, dump the xml, then delete METADATA_ONLY. That is precisely the
	# sequence vmsync's own DeleteCheckpointIfExists documents as the orphan
	# factory, so the fixture is the real defect rather than an approximation.
	#
	# Evidence first, verdict second. The interesting failure here is not "the
	# fixture did not appear" but WHICH of two very different things happened:
	# libvirt created no bitmap at all, or it created one that qemu-img cannot
	# see while qemu holds the image. The second would mean vmsync's own orphan
	# audit is blind on a running source, since it reads bitmaps exactly this
	# way -- a bigger finding than the one this stage set out to test.
	#
	# The fixture xml was written with the helpers above, alongside the oracle
	# that shares it.
	# visible_live, orphan_proven and inherited carry what is known about the
	# FIXTURE down to P4, which cannot interpret its own reading without them: on
	# a host where the bitmap is unreadable while live, "not there now" means the
	# delete worked only if something was there to begin with. Without that the
	# stage reports the adopt route working on a host that never made a bitmap.
	local visible_live=no orphan_proven=unknown inherited=no settled=
	local dumped="$RUN_DIR/${sc}.dumped.xml"
	: > "$dumped"

	out="$(virsh_uri "$SOURCE_URI" checkpoint-create "$SOURCE_DOMAIN" --xmlfile "$PROBE_XML" 2>&1)" && rc=0 || rc=$?

	# Matched on qemu's own words, not libvirt's. virsh_uri runs under LC_ALL=C,
	# but that only localises the client: libvirtd formats its errors server-side
	# in the daemon's locale, so on a French host this arrives as "erreur interne
	# : Impossible d'executer la commande QEMU 'transaction' : Bitmap already
	# exists: ...". The qemu substring comes through untranslated because libvirt
	# appends it verbatim, which is why the test is on that half.
	case "$out" in
	*"Bitmap already exists"*)
		# qemu has just said a bitmap of this name exists, while the evidence
		# printed above shows qemu-img reporting none and libvirt listing no
		# checkpoint for it. That is not a capability problem and not a reason to
		# stand down: it IS the fixture, already present, left by an earlier run
		# that could not clear it. It also settles the discriminator from the
		# error text alone, without stopping the domain -- qemu's refusal is
		# proof the bitmap exists, and the evidence above is proof qemu-img
		# cannot see it.
		inherited=yes
		# qemu, not yes. The refusal proves qemu holds SOME bitmap of that name
		# -- its lookup does not filter by persistence -- so it does not by
		# itself prove a persistent bitmap is in the image. What follows may
		# rely on qemu's own view, which is what this establishes, and must not
		# claim anything about the file.
		orphan_proven=qemu
		# Reaching this at all is now a finding in its own right: probe_reset
		# asked qemu for this exact name and was told it was free. A refusal
		# here means qemu accepted a create of it, accepted the delete, and
		# then refused the next create of the same name -- so the stage carries
		# on with the orphan it has rather than pretending the reset held.
		warn "qemu reported $probe free during the reset and has now refused it as already existing; the reset's own check does not hold on this host"
		fo_check "$sc" "a checkpoint's bitmap is visible in the live image" 1 \
			"qemu refused to create $probe because it already holds a bitmap of that name, while qemu-img reported none and libvirt listed no checkpoint for it. The read vmsync's own audit uses (disk.BitmapNames over qemu-img info --force-share, from cmd/vmsync/bitmaps.go) therefore does not see what qemu will refuse the next sync over. Whether the bitmap is in the FILE is a separate question this does not answer -- qemu's lookup does not filter by persistence"
		log "   INHERITED FIXTURE: $probe is already an orphan on $SOURCE_DOMAIN, so the stage adopts that one rather than manufacturing another. Clearing it is now the same experiment as proving the adopt route."
		results_row "$CSV" "$sc" a_metadata_only_delete_leaves_the_bitmap_behind SKIP "" "" "" "" "" "SKIP fixture inherited from an earlier run"
		;;
	esac

	if [ "$inherited" = no ] && [ "$rc" != 0 ]; then
		warn "SKIP stage 22: checkpoint-create failed on $SOURCE_DOMAIN: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200). Does this libvirt/qemu support checkpoints (libvirt >= 5.6, qemu >= 4.2)?"
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP checkpoint-create failed"
		probe_cleanup
		return 0
	fi

	if [ "$inherited" = no ]; then
		# Dumped while the checkpoint still exists, because P3a needs libvirt's
		# own description of it and after the --metadata delete below there is
		# nowhere left to get one -- that absence is what makes an orphan an
		# orphan, and why P3b rather than P3a is the check that matters.
		virsh_uri "$SOURCE_URI" checkpoint-dumpxml "$SOURCE_DOMAIN" "$probe" > "$dumped" 2>/dev/null || true

		# What each side says it has, right now, verbatim. These lines are the
		# stage's real output: every verdict below is derived from them, so when
		# a verdict is surprising its evidence is already in the log.
		log "   EVIDENCE after checkpoint-create:"
		log "     virsh checkpoint-list --name: $(virsh_uri "$SOURCE_URI" checkpoint-list "$SOURCE_DOMAIN" --name 2>&1 | tr '\n' ' ' | cut -c1-200)"
		log "     qemu-img bitmaps in the LIVE image: $(raw_bitmaps)"
		log "     virsh checkpoint-dumpxml: $(tr -d '\n' < "$dumped" | tr -s ' ' | cut -c1-300)"

		if ! cp_listed "$probe"; then
			warn "SKIP stage 22: checkpoint-create returned success but $probe is not in checkpoint-list, so there is nothing to orphan. That is a libvirt-side question rather than the one this stage asks."
			results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP checkpoint not listed after create"
			probe_cleanup
			return 0
		fi

		# THE discriminator, and a finding in its own right either way.
		bitmap_present "$probe" && visible_live=yes
		[ "$visible_live" = yes ] && orphan_proven=yes
		# MEASURED, not graded. Which of the two answers this host gives is a
		# property of qemu and qcow2, not a thing vmsync got right or wrong, so
		# a FAIL here would make the stage permanently red on a host that is
		# behaving normally -- and a stage whose verdict is always red is one
		# nobody reads. The consequence is reported loudly and the verdict is
		# left for the checks that grade something.
		if [ "$visible_live" = yes ]; then
			fo_check "$sc" "a checkpoint's bitmap is visible in the live image" 0
		else
			warn "FINDING: libvirt made checkpoint $probe and qemu-img does not report its bitmap while $SOURCE_DOMAIN runs, so on this host a bitmap created during the current qemu's life is not in the image yet -- a restart is what puts it there. That is the read vmsync's orphan audit is built on (disk.BitmapNames over qemu-img info --force-share, cmd/vmsync/bitmaps.go), so until this domain restarts that audit cannot see an orphan made during this qemu's life. The checks below do not depend on it: they ask qemu."
			results_row "$CSV" "$sc" "a_checkpoint's_bitmap_is_visible_in_the_live_image" SKIP "" "" "" "" "" "SKIP measured: not in the image yet"
		fi

		virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" --checkpointname "$probe" --metadata >/dev/null 2>&1 || true
		log "   EVIDENCE after checkpoint-delete --metadata:"
		log "     virsh checkpoint-list --name: $(virsh_uri "$SOURCE_URI" checkpoint-list "$SOURCE_DOMAIN" --name 2>&1 | tr '\n' ' ' | cut -c1-200)"
		log "     qemu-img bitmaps in the LIVE image: $(raw_bitmaps)"

		if cp_listed "$probe"; then
			fo_check "$sc" "a metadata-only delete leaves the bitmap behind" 1 \
				"the checkpoint is still listed after a --metadata delete, so the orphan factory did not run"
			probe_cleanup
			return 0
		fi

		if [ "$visible_live" = yes ]; then
			orphan_proven=file
			fo_check "$sc" "a metadata-only delete leaves the bitmap behind" 0
			log "   orphan manufactured: $probe is in $active with no libvirt checkpoint"
		else
			# qemu-img cannot answer here, so ask qemu -- live, with no
			# shutdown. This replaces the old "stop the domain and look in the
			# file" discriminator, which could not be read either way round: a
			# clean shutdown is itself when a persistent bitmap gets written
			# into the image, so finding one afterwards never distinguished
			# "it was already there" from "closing the image put it there".
			qemu_holds_probe && settled=0 || settled=$?
			case "$settled" in
			0)
				orphan_proven=qemu
				fo_check "$sc" "a metadata-only delete leaves the bitmap behind" 0
				log "   orphan manufactured, and qemu says so itself: it refuses to create $probe again while qemu-img reports no such bitmap in $active and libvirt lists no checkpoint for it"
				;;
			1)
				orphan_proven=no
				fo_check "$sc" "a metadata-only delete leaves the bitmap behind" 1 \
					"qemu accepted a fresh $probe right after the metadata-only delete, so it is not holding a bitmap of that name: the delete took the bitmap with it, or none was made. Either way this host does not produce the orphan the stage needs, and nothing below would be testing one"
				probe_cleanup
				return 0
				;;
			*)
				log "   NOTE: neither qemu-img nor qemu gave a usable answer about $probe; what follows cannot lean on the fixture existing"
				results_row "$CSV" "$sc" a_metadata_only_delete_leaves_the_bitmap_behind SKIP "" "" "" "" "" "SKIP existence of the bitmap unresolved"
				;;
			esac

			# Only when qemu could not answer either, and only on request: this
			# is the one reading that speaks about the FILE rather than about
			# qemu's list, and it costs a stop and a start.
			if [ "$orphan_proven" = unknown ]; then
				settle_stopped "$probe" && settled=0 || settled=$?
				case "$settled" in
				0)
					orphan_proven=file
					fo_check "$sc" "a persistent bitmap of that name is in the image once the domain is down" 0
					log "   FINDING: with the domain down the bitmap is in $active. Note what this does NOT say: the clean shutdown is itself when qemu writes a persistent bitmap out, so this does not establish the bitmap was in the file while the domain ran -- only that it is there now, which is enough for it to block every later sync"
					;;
				1)
					orphan_proven=no
					fo_check "$sc" "a persistent bitmap of that name is in the image once the domain is down" 1 \
						"with the domain shut off there is still no $probe in $active, and a clean shutdown is exactly when a persistent bitmap would have been written there -- so none was made, and the orphan this stage tried to build does not exist"
					;;
				*) log "   set PROBE_MAY_STOP_SOURCE=yes to read $active directly (it stops and restarts $SOURCE_DOMAIN)" ;;
				esac
			fi
		fi
	fi

	# --- P3a. redefine from libvirt's own dumped xml ------------------------
	#
	# There is nothing to dump for an inherited orphan -- no checkpoint, which is
	# what makes it one -- so reporting a refusal here would be a failure
	# invented out of a description the stage never had. P3b is the check for
	# that case, and it is the one that matters anyway.
	if [ "$inherited" = yes ]; then
		log "   SKIP P3a: $probe was already an orphan, so libvirt has no description of it to redefine from. That is the real case, and P3b is the check for it."
		results_row "$CSV" "$sc" "redefine_from_libvirt's_own_dumped_xml_is_accepted" SKIP "" "" "" "" "" "SKIP no dumped xml for an inherited orphan"
	elif [ -s "$dumped" ] && virsh_uri "$SOURCE_URI" checkpoint-create "$SOURCE_DOMAIN" --xmlfile "$dumped" --redefine >/dev/null 2>&1 && cp_listed "$probe"; then
		fo_check "$sc" "redefine from libvirt's own dumped xml is accepted" 0
		# Put it back to orphaned so P3b tests the case that matters.
		virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" --checkpointname "$probe" --metadata >/dev/null 2>&1 || true
	else
		fo_check "$sc" "redefine from libvirt's own dumped xml is accepted" 1 \
			"even libvirt's own checkpoint description was refused on redefine, so the adopt route is not available at all on this libvirt"
	fi

	# --- P3b. redefine from the xml VMSYNC would have to build --------------
	#
	# THE check this stage exists for. A real orphan has no dumped xml anywhere --
	# that is what makes it an orphan -- so vmsync would have to construct the
	# metadata from the bitmap name and the disk it sits on. If libvirt refuses
	# this but accepted P3a, the adopt route is only usable where the metadata
	# was never actually lost, which is not the reported case.
	# Four candidate shapes, cheapest first, because "libvirt refused" and
	# "libvirt refused THIS description" are different answers and only the
	# second one is useful. The first hardware run was refused for
	# "missing creationTime from existing checkpoint" and the stage reported
	# that the adopt route needed a different answer -- a conclusion the error
	# did not support. What vmsync has to construct is whichever shape libvirt
	# takes, so the stage reports exactly that, and the error for each shape it
	# would not take.
	local built="$RUN_DIR/${sc}.built"
	local now shape accepted= adopted_xml=
	now="$(date +%s)"

	# 1. name and the disk. What a caller would try first.
	cat > "$built.1.xml" <<XML
<domaincheckpoint>
  <name>$probe</name>
  <disks>
    <disk name='$TAMPER_DISK_DEV' checkpoint='bitmap' bitmap='$probe'/>
  </disks>
</domaincheckpoint>
XML
	# 2. plus creationTime, which REDEFINE demands of an existing checkpoint.
	cat > "$built.2.xml" <<XML
<domaincheckpoint>
  <name>$probe</name>
  <creationTime>$now</creationTime>
  <disks>
    <disk name='$TAMPER_DISK_DEV' checkpoint='bitmap' bitmap='$probe'/>
  </disks>
</domaincheckpoint>
XML
	# 3. plus the domain definition, which libvirt's own checkpoint dumps carry
	# and may require back. --inactive for the persistent config: the live one
	# carries a runtime id that is not part of the definition.
	local domxml="$RUN_DIR/${sc}.domain.xml"
	virsh_uri "$SOURCE_URI" dumpxml --inactive "$SOURCE_DOMAIN" 2>/dev/null \
		| grep -v '^<?xml' > "$domxml" || true
	{
		printf '<domaincheckpoint>\n  <name>%s</name>\n  <creationTime>%s</creationTime>\n' "$probe" "$now"
		printf '  <disks>\n    <disk name=%s checkpoint=%s bitmap=%s/>\n  </disks>\n' \
			"'$TAMPER_DISK_DEV'" "'bitmap'" "'$probe'"
		cat "$domxml"
		printf '</domaincheckpoint>\n'
	} > "$built.3.xml"
	# 4. plus a parent, for a libvirt that wants the orphan placed in the chain
	# it already has. Only built when there IS a leaf to parent it to.
	local leaf
	leaf="$(virsh_uri "$SOURCE_URI" checkpoint-list "$SOURCE_DOMAIN" --name 2>/dev/null | grep -v '^$' | tail -1 || true)"
	if [ -n "$leaf" ] && [ "$leaf" != "$probe" ]; then
		{
			printf '<domaincheckpoint>\n  <name>%s</name>\n  <creationTime>%s</creationTime>\n' "$probe" "$now"
			printf '  <parent>\n    <name>%s</name>\n  </parent>\n' "$leaf"
			printf '  <disks>\n    <disk name=%s checkpoint=%s bitmap=%s/>\n  </disks>\n' \
				"'$TAMPER_DISK_DEV'" "'bitmap'" "'$probe'"
			cat "$domxml"
			printf '</domaincheckpoint>\n'
		} > "$built.4.xml"
	fi

	for shape in "1:name and disk only" "2:plus creationTime" "3:plus creationTime and the domain definition" "4:plus creationTime, parent $leaf and the domain definition"; do
		local n="${shape%%:*}" what="${shape#*:}"
		[ -s "$built.$n.xml" ] || continue
		out="$(virsh_uri "$SOURCE_URI" checkpoint-create "$SOURCE_DOMAIN" --xmlfile "$built.$n.xml" --redefine 2>&1)" && rc=0 || rc=$?
		if [ "$rc" = 0 ] && cp_listed "$probe"; then
			accepted="$what"
			adopted_xml="$built.$n.xml"
			log "   libvirt ACCEPTED the redefine from shape $n ($what)"
			break
		fi
		log "   libvirt refused shape $n ($what): $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)"
	done

	if [ -n "$accepted" ]; then
		fo_check "$sc" "redefine from a hand-built xml is accepted" 0
		log "   WHAT VMSYNC MUST BUILD: $accepted. The xml is in $built.*.xml."
	else
		fo_check "$sc" "redefine from a hand-built xml is accepted" 1 \
			"libvirt refused every shape tried, the richest being a full dumped domain definition with creationTime and a parent -- so on this libvirt there is no description vmsync could construct for an orphan it has no metadata for, and the live-source case needs a different answer. The attempted xml and each refusal are above and in $built.*.xml"
		probe_cleanup
		return 0
	fi

	# --- P4. does deleting the adopted checkpoint remove the bitmap? --------
	out="$(virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" --checkpointname "$probe" 2>&1)" && rc=0 || rc=$?
	log "   EVIDENCE after deleting the adopted checkpoint: exit $rc, bitmaps: $(raw_bitmaps)"
	if [ "$visible_live" != yes ]; then
		# The removal has to be confirmed through whichever oracle established
		# the fixture in the first place. Asking a different one invites the
		# vacuous pass: a live qemu-img read reports "gone" for a bitmap it
		# could never see, and a post-shutdown read reports "gone" for one that
		# was only ever in qemu's memory. The adopt and the delete themselves
		# still ran against a RUNNING domain, which is the part under test.
		if [ "$rc" = 0 ] && ! cp_listed "$probe" && [ "$orphan_proven" = qemu ]; then
			log "   libvirt accepted the delete of the adopted checkpoint; asking qemu whether the bitmap went with it"
			qemu_holds_probe && settled=0 || settled=$?
			case "$settled" in
			1)
				fo_check "$sc" "deleting the adopted checkpoint removes the bitmap" 0
				log "   ADOPT ROUTE WORKS: adopt and delete both ran against a RUNNING domain, and qemu now accepts $probe again -- it is no longer holding that bitmap"
				;;
			0)
				fo_check "$sc" "deleting the adopted checkpoint removes the bitmap" 1 \
					"libvirt accepted both the redefine and the delete, but qemu still refuses to create $probe, so it still holds that bitmap. The adopt route clears libvirt's record and leaves the orphan it was supposed to remove"
				# Stops here, as the file-oracle branch does. The paused repeat
				# only asks whether the same sequence also works paused, which
				# is not a question worth more state churn once it is known not
				# to work running.
				probe_cleanup
				return 0
				;;
			*)
				log "   qemu gave no usable answer about whether the bitmap went"
				results_row "$CSV" "$sc" deleting_the_adopted_checkpoint_removes_the_bitmap SKIP "" "" "" "" "" "SKIP removal unresolved"
				;;
			esac
		elif [ "$rc" = 0 ] && ! cp_listed "$probe" && [ "$orphan_proven" = file ]; then
			log "   libvirt accepted the delete of the adopted checkpoint; the file half needs a read with the domain down"
			settle_stopped "$probe" && settled=0 || settled=$?
			case "$settled" in
			1)
				fo_check "$sc" "deleting the adopted checkpoint removes the bitmap" 0
				log "   ADOPT ROUTE WORKS: adopt and delete both ran against a RUNNING domain and the bitmap is gone from $active"
				;;
			0)
				fo_check "$sc" "deleting the adopted checkpoint removes the bitmap" 1 \
					"libvirt accepted both the redefine and the delete, but with the domain shut off $probe is still in $active -- the adopt route clears libvirt's record and leaves the bitmap, which is the same orphan it set out to remove"
				;;
			*)
				log "   whether the bitmap went with it is not readable while the domain runs; PROBE_MAY_STOP_SOURCE=yes settles it"
				results_row "$CSV" "$sc" deleting_the_adopted_checkpoint_removes_the_bitmap SKIP "" "" "" "" "" "SKIP bitmap not readable while live"
				;;
			esac
		elif [ "$rc" = 0 ] && ! cp_listed "$probe"; then
			# libvirt took the delete, but no bitmap was ever shown to exist, so
			# a later read finding none would mean nothing. Reading "gone" off an
			# orphan that was never there is how this check passed on a host
			# where the fixture had failed.
			log "   libvirt accepted the delete of the adopted checkpoint, but no bitmap was ever shown to exist (orphan_proven=$orphan_proven), so its removal cannot be claimed"
			results_row "$CSV" "$sc" deleting_the_adopted_checkpoint_removes_the_bitmap SKIP "" "" "" "" "" "SKIP no bitmap proven to remove"
		else
			fo_check "$sc" "deleting the adopted checkpoint removes the bitmap" 1 \
				"exit $rc, still listed=$(cp_listed "$probe" && echo yes || echo no): $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200). Either libvirt will not delete a checkpoint it has just accepted a redefine for, or there was no bitmap to delete and the redefine was taken on description alone -- which of the two cannot be told apart from here, since the bitmap was never readable. PROBE_MAY_STOP_SOURCE=yes settles it"
			probe_cleanup
			return 0
		fi
	elif [ "$rc" = 0 ] && ! bitmap_present "$probe" && ! cp_listed "$probe"; then
		fo_check "$sc" "deleting the adopted checkpoint removes the bitmap" 0
		log "   ADOPT ROUTE WORKS on a running domain: the bitmap is gone from $active"
	else
		fo_check "$sc" "deleting the adopted checkpoint removes the bitmap" 1 \
			"exit $rc, bitmap_present=$(bitmap_present "$probe" && echo yes || echo no): $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200). Adoption succeeded but the delete did not take the bitmap away, which is the half that matters"
		probe_cleanup
		return 0
	fi

	# --- P5. and the same while PAUSED -------------------------------------
	#
	# -reinit -start brings a shut-off source up PAUSED before the chain drop, so
	# the paused case is the maintainer's exact failing scenario rather than a
	# variation on it.
	if virsh_uri "$SOURCE_URI" suspend "$SOURCE_DOMAIN" >/dev/null 2>&1; then
		# Step by step rather than one chained condition, because a paused qemu
		# still holds the image: when the bitmap is unreadable the chain would
		# break at the first link and report "paused does not work" when what
		# actually happened is "this host cannot see the bitmap either way".
		local p_adopt=1 p_del=1
		virsh_uri "$SOURCE_URI" checkpoint-create "$SOURCE_DOMAIN" --xmlfile "$PROBE_XML" >/dev/null 2>&1 || true
		virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" --checkpointname "$probe" --metadata >/dev/null 2>&1 || true
		if virsh_uri "$SOURCE_URI" checkpoint-create "$SOURCE_DOMAIN" --xmlfile "$adopted_xml" --redefine >/dev/null 2>&1; then
			p_adopt=0
			if virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" --checkpointname "$probe" >/dev/null 2>&1; then
				p_del=0
			fi
		fi
		log "   EVIDENCE while PAUSED: redefine accepted=$p_adopt, delete accepted=$p_del (0 = accepted), bitmaps: $(raw_bitmaps)"
		if [ "$visible_live" != yes ] && [ "$p_del" = 0 ]; then
			# qemu answers while paused just as it does while running, so the
			# paused case gets a real verdict rather than the SKIP it used to
			# get for being unreadable through qemu-img.
			qemu_holds_probe && settled=0 || settled=$?
			case "$settled" in
			1) fo_check "$sc" "the same works while the domain is paused" 0 ;;
			0)
				fo_check "$sc" "the same works while the domain is paused" 1 \
					"libvirt accepted the adopt and the delete while $SOURCE_DOMAIN was paused, but qemu still holds the bitmap afterwards -- and paused is the state -reinit -start puts a source into"
				;;
			*)
				log "   libvirt's half of the paused sequence: redefine=$p_adopt delete=$p_del (0 = accepted); qemu gave no usable answer about the bitmap"
				results_row "$CSV" "$sc" the_same_works_while_the_domain_is_paused SKIP "" "" "" "" "" "SKIP paused removal unresolved"
				;;
			esac
		elif [ "$visible_live" != yes ]; then
			log "   libvirt refused part of the paused sequence: redefine=$p_adopt delete=$p_del (0 = accepted)"
			fo_check "$sc" "the same works while the domain is paused" 1 \
				"the adopt-then-delete sequence was not even accepted while $SOURCE_DOMAIN was paused (redefine accepted=$p_adopt, delete accepted=$p_del, 0 = accepted) -- and paused is the state -reinit -start puts a source into"
		elif [ "$p_del" = 0 ] && ! bitmap_present "$probe"; then
			fo_check "$sc" "the same works while the domain is paused" 0
		else
			fo_check "$sc" "the same works while the domain is paused" 1 \
				"the adopt-then-delete sequence did not clear $probe while $SOURCE_DOMAIN was paused (redefine accepted=$p_adopt, delete accepted=$p_del, 0 = accepted) -- and paused is the state -reinit -start puts a source into"
		fi
		virsh_uri "$SOURCE_URI" resume "$SOURCE_DOMAIN" >/dev/null 2>&1 || \
			warn "could not resume $SOURCE_DOMAIN after the paused probe -- resume it by hand ('virsh -c $SOURCE_URI resume $SOURCE_DOMAIN')"
	else
		log "   SKIP: could not suspend $SOURCE_DOMAIN, so the paused case is untested"
		results_row "$CSV" "$sc" the_same_works_while_the_domain_is_paused SKIP "" "" "" "" "" "SKIP suspend failed"
	fi

	probe_cleanup
	unset -f probe_cleanup
	return 0
}

# reinit_missing_bitmap: the mirror image of stage 23's orphan. Libvirt lists a
# vmsync checkpoint and no disk carries its bitmap, which is what a source host
# that lost power comes back with. Libvirt refuses to delete such a checkpoint,
# and -reinit has to get past that.
#
# Planted with a REDEFINE, which libvirt accepts without looking for the bitmap.
# So the state is made on a running source, without killing its qemu.
reinit_missing_bitmap() {
	local sc="$1" ghost=vmsync-cpt-2510010000-dead-099002
	local done_label="-reinit gets past a checkpoint whose bitmap is gone"
	local gone_label="that checkpoint is gone afterwards"
	local x="$RUN_DIR/${sc}.ghost.xml" ok=0

	if [ "$DRY_RUN" = yes ]; then
		fo_check "$sc" "$done_label" 0
		fo_check "$sc" "$gone_label" 0
		return 0
	fi

	cat > "$x" <<XML
<domaincheckpoint>
  <name>$ghost</name>
  <creationTime>$(date +%s)</creationTime>
  <disks>
    <disk name='$TAMPER_DISK_DEV' checkpoint='bitmap' bitmap='$ghost'/>
  </disks>
</domaincheckpoint>
XML
	if ! virsh_uri "$SOURCE_URI" checkpoint-create "$SOURCE_DOMAIN" --xmlfile "$x" --redefine >/dev/null 2>&1; then
		ungraded_row "$sc" "$done_label" SKIP "libvirt refused the redefine, so there is no checkpoint without a bitmap to test against"
		ungraded_row "$sc" "$gone_label" SKIP "nothing was planted"
		return 0
	fi
	# The premise, checked: a libvirt that deletes it normally would let the
	# rebuild pass without the fallback this exists to exercise.
	if virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" --checkpointname "$ghost" >/dev/null 2>&1; then
		ungraded_row "$sc" "$done_label" N/A "this libvirt deletes a checkpoint whose bitmap is missing, so nothing here could stop a rebuild"
		ungraded_row "$sc" "$gone_label" N/A "libvirt already deleted it"
		return 0
	fi

	bench_sync "$sc" missing-bitmap -reinit
	if [ "$RUN_RC" = 0 ]; then ok=0; else ok=1; fi
	fo_check "$sc" "$done_label" "$ok" \
		"exit $RUN_RC with $ghost listed and no bitmap behind it. A source host that lost power is in this state, and no other verb gets a pair out of it. $(log_reason "$RUN_LOG")"
	if cp_listed "$ghost"; then ok=1; else ok=0; fi
	fo_check "$sc" "$gone_label" "$ok" \
		"libvirt still lists $ghost, so the next sync finds a chain with two ends and refuses"

	if cp_listed "$ghost"; then
		virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" --checkpointname "$ghost" --metadata >/dev/null 2>&1 || \
			warn "could not remove $ghost from $SOURCE_DOMAIN -- every sync of it will refuse until you run 'virsh -c $SOURCE_URI checkpoint-delete $SOURCE_DOMAIN --checkpointname $ghost --metadata'"
	fi
	return 0
}

stage_reinit_orphan() {
	log "=== Stage 23: -reinit must clear an orphaned bitmap on a RUNNING source ==="
	local sc=reinit-orphan
	local fo_ok=0

	# Stage 22 established that an orphan CAN be cleared on a live domain. This
	# one checks that vmsync does it, which is a different question and the only
	# one an operator cares about.
	#
	# THE NAME MATTERS, and it is deliberately inside the real chain's range:
	# vmsync-cpt-000001 is the name -reinit's own new chain will take, so the
	# planted orphan is a genuine collision rather than a bitmap sitting
	# harmlessly out of the way. That exercises both halves of the fix at once --
	# the sweep after the chain drop, and, if the sweep could not see the bitmap
	# (which on a host where a fresh bitmap is not yet in the image it cannot),
	# the self-healing retry inside StartBackup when qemu refuses the name.
	# Either way the run has to finish and the bitmap has to be gone.
	#
	# It also means a stage that dies halfway leaves the pair in exactly the
	# state this feature exists to fix, so the cleanup below adopts and deletes
	# rather than printing a recipe.
	# A DEAD GENERATION'S NAME, fixed and obviously not this chain's.
	#
	# This was vmsync-cpt-000001, chosen because the rebuild under test used to
	# produce exactly that name, so the planted orphan was a genuine collision
	# and a clean exit was itself proof it had been cleared. Checkpoint names
	# carry a generation token now: the rebuild mints its own, so no plant can
	# collide with it and that inference is gone. What the stage measures
	# instead is that the rebuild CLEARS a dead generation's leftover and mints
	# a generation of its own -- and both of those are observed directly, which
	# the collision-based version could not do.
	#
	# The date half is deliberately in the past and the random half is a word,
	# so a leftover is unmistakable in any state this stage dies in. The number
	# is far outside the range a real chain counts into, for the same reason.
	local probe=vmsync-cpt-2510010000-dead-099001
	local held=2

	if [ "$DRY_RUN" = yes ]; then
		log "   (would plant an orphaned $probe on $SOURCE_DOMAIN and -reinit the pair)"
		fo_check "$sc" "the planted bitmap is an orphan qemu holds" 0
		fo_check "$sc" "-reinit completed" 0
		fo_check "$sc" "the replica still matches the source" 0
		fo_check "$sc" "the orphan is gone from qemu" 0
		fo_check "$sc" "the rebuilt chain carries a new generation" 0
		fo_check "$sc" "the sync after it is incremental" 0
		reinit_missing_bitmap "$sc"
		return 0
	fi

	if [ -z "${SOURCE_HOST:-}" ] || [ -z "${TAMPER_DISK_DEV:-}" ]; then
		warn "SKIP stage 23: needs SOURCE_HOST and TAMPER_DISK_DEV in $CONF -- it inspects the source's own image file."
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP SOURCE_HOST/TAMPER_DISK_DEV unset"
		return 0
	fi
	if [ "$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)" != running ]; then
		warn "SKIP stage 23: $SOURCE_DOMAIN is not running, and a stopped source is the case that already worked -- qemu-img removes the bitmaps directly. Start it and re-run."
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP source not running"
		return 0
	fi

	local active
	active="$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$TAMPER_DISK_DEV")" || true
	if [ -z "$active" ]; then
		warn "SKIP stage 23: could not resolve $SOURCE_DOMAIN's active path for dev='$TAMPER_DISK_DEV'."
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP source disk path unresolved"
		return 0
	fi
	log "   planting against $SOURCE_DOMAIN dev=$TAMPER_DISK_DEV path=$active on $SOURCE_HOST"

	PROBE_ACTIVE="$active"
	PROBE_NAME="$probe"
	PROBE_XML="$RUN_DIR/${sc}.checkpoint.xml"
	# Written HERE, not left to plant_orphan below: probe_reset asks qemu
	# whether the name is free by sending this file, and it runs first.
	write_probe_fixture

	orphan_cleanup() {
		# Adopt and delete, not a warning with instructions: this stage plants a
		# bitmap in the chain's own name space, so leaving it would break every
		# later sync for the pair -- including the rest of this bench run.
		#
		# A checkpoint of that name is the HEALTHY end state, not something to
		# clean up: a completed rebuild owns it, with its record in libvirt and
		# the replica built from it. Removing that would undo the run's own
		# result and leave the next sync a full one.
		if cp_listed "$probe"; then
			return 0
		fi
		if probe_gone; then
			return 0
		fi
		log "   cleaning up: $probe is still held, adopting and deleting it"
		if adopt_and_delete && probe_gone; then
			log "   cleaned up: qemu accepts $probe again"
			return 0
		fi
		warn "stage 23 may have LEFT $probe ON $SOURCE_DOMAIN -- the adoption either failed or could not be confirmed gone afterwards. Nothing will ever use it and nothing removes it on its own, so it is space in the qcow2 until somebody clears it -- and because a rebuilt chain mints a new generation, no later sync collides with it and nothing will fail over it. Clear it with 'virsh -c $SOURCE_URI checkpoint-create $SOURCE_DOMAIN --xmlfile $PROBE_XML.adopt --redefine' then 'virsh -c $SOURCE_URI checkpoint-delete $SOURCE_DOMAIN --checkpointname $probe', or shut the domain down and 'qemu-img bitmap --remove -f qcow2 $active $probe'."
		results_row "$CSV" "$sc" cleanup 1 "" "" "" "" "" "FAIL left $probe behind"
	}

	if ! probe_reset; then
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP no clean starting point"
		return 0
	fi

	# --- the fixture, built BY VMSYNC ---------------------------------------
	#
	# A sync first, then drop libvirt's record of the checkpoint it made. That
	# is the orphan factory the engine documents, and having vmsync make it
	# covers something a hand-written fixture cannot: vmsync checkpoints EVERY
	# qcow2 disk it manages, so a real orphan is on all of them. A fixture
	# naming one disk would leave the adopt-then-delete route claiming a bitmap
	# the other disks do not carry, the delete would fail looking for it, and
	# the stage would report a failure that exists only in its own fixture. On a
	# single-disk domain that difference never shows; the pair this was written
	# against has two.
	#
	# It also fixes the name by construction: a rebuilt chain starts at
	# vmsync-cpt-000001, which is the name the -reinit below will want.
	#
	# -reinit for the SEED too, not a plain sync. A plain full sync refuses to
	# overwrite a target disk that already exists -- deliberately, since
	# overwriting one is destructive -- so seeding that way stood down on any
	# pair that already had a replica, which is every pair this stage would ever
	# run against. -reinit displaces the existing disks first, according to
	# -replaced-disk-action, and that is the only thing here that may do so.
	log_state "before seeding"
	bench_sync "$sc" seed -reinit
	if [ "$RUN_RC" != 0 ]; then
		warn "SKIP $sc: the seeding sync failed (exit $RUN_RC), so there is no checkpoint to orphan and nothing below would be testing anything. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP seeding sync failed"
		return 0
	fi
	log_state "after the seeding rebuild"

	# PLANTED, not taken from the seed. The seed's own checkpoint belongs to a
	# live chain; what this stage needs is a bitmap from a chain that is GONE,
	# which is what an interrupted rebuild leaves and what -reinit has to
	# clear. Creating it and then dropping libvirt's record of it is the
	# documented orphan factory, and it is what stage 22 proved can be undone.
	# plant_orphan does it, and says which of its six ways it failed: this
	# stand-down used to read "no orphan was produced" whatever went wrong,
	# which names a host behaviour and sent a reader looking at the host when
	# the cause was a refused create.
	if ! plant_orphan; then
		warn "SKIP $sc: $PLANT_REASON"
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP $PLANT_VERDICT"
		orphan_cleanup
		return 0
	fi
	log_state "after dropping its metadata, which is the defect being planted"
	fo_check "$sc" "the planted bitmap is an orphan qemu holds" 0
	log "   fixture: vmsync made $probe across its own disks, libvirt now lists no checkpoint for it, and qemu still holds it -- an orphan, exactly as a bad rebuild leaves one"

	# --- the test -----------------------------------------------------------
	#
	# A plain -reinit, which is the whole point: an operator hitting this does
	# not pass anything special, and before the fix every run of this command
	# failed at the same place with the same advice.
	# THIS is the assertion that the orphan was cleared, and it looks like it is
	# only checking the exit code.
	#
	# The planted name is the one -reinit's new chain takes, so if the orphan
	# were still there qemu would refuse that very checkpoint and the run would
	# exit non-zero -- which is the failure every run of this command used to
	# hit. A clean exit therefore cannot happen with the orphan still in place.
	#
	# Asking "does qemu still hold the name" instead would prove nothing: after
	# a successful rebuild qemu holds it legitimately, as the new chain's first
	# checkpoint. That reading cannot tell a surviving orphan from a healthy
	# replica, and it reported one as the other until the stub harness showed
	# every mode failing the same check.
	bench_sync "$sc" reinit -reinit
	if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "-reinit completed" "$fo_ok" \
		"exit $RUN_RC against a source carrying an orphaned $probe. $(log_reason "$RUN_LOG")"
	if [ "$RUN_RC" != 0 ]; then
		orphan_cleanup
		return 0
	fi

	# THE ASSERTION CHANGED, and the old one would now fail by design.
	#
	# It used to read "the name is a real checkpoint afterwards", because the
	# rebuilt chain restarted at vmsync-cpt-000001 -- the planted orphan's own
	# name -- so a clean exit was itself proof the orphan had gone, and the end
	# state was a checkpoint of that name. Checkpoint names carry a generation
	# token now: the rebuild mints a new generation, so it never asks for the
	# orphan's name and libvirt will never list it again.
	#
	# What the token gives back is better than the inference it removed. The
	# stage could not previously ask "does qemu still hold that name", and said
	# why: "after a successful rebuild qemu holds it legitimately, as the new
	# chain's first checkpoint ... that reading cannot tell a surviving orphan
	# from a healthy replica". It can now -- the healthy replica's names carry a
	# different token -- so the orphan's disappearance is observed directly
	# instead of inferred from an exit code.
	#
	# qemu_holds_probe and not the image: qemu-img reads the file, which lags
	# what qemu holds, and this question is about what qemu holds right now.
	# Its own contract is 0 = still held, 1 = gone, 2 = inconclusive.
	qemu_holds_probe && held=0 || held=$?
	case "$held" in
	1)
		fo_check "$sc" "the orphan is gone from qemu" 0
		;;
	0)
		fo_check "$sc" "the orphan is gone from qemu" 1 \
			"-reinit exited 0 but qemu still holds a bitmap called $probe, and libvirt lists no checkpoint for it -- so the rebuild left the orphan exactly where it was. It no longer blocks a sync, which is why the exit code cannot see it: the leak is now silent and only this check and the per-sync report can find it"
		;;
	*)
		results_row "$CSV" "$sc" the_orphan_is_gone_from_qemu SKIP "" "" "" "" "" "SKIP existence probe inconclusive"
		log "   SKIP: the existence probe could not answer whether qemu still holds $probe, so this run cannot say either way"
		;;
	esac

	# AND THE REBUILD MINTED A GENERATION rather than reusing the one whose
	# leftovers it just cleared. Without this, a build that carried the old
	# token forward onto the new chain would pass everything above: the orphan
	# would be cleared, the run would exit 0, and the next incremental would
	# build on a name indistinguishable from the dead generation's -- which is
	# the whole defect the token exists to remove.
	local new_tip new_token
	new_tip="$(virsh_uri "$SOURCE_URI" checkpoint-list "$SOURCE_DOMAIN" --name 2>/dev/null | grep '^vmsync-cpt-' | head -1 || true)"
	new_token="$(printf '%s' "$new_tip" | sed -n 's/^vmsync-cpt-\([0-9]\{10\}-[0-9a-f]\{4\}\)-[0-9]\{1,\}$/\1/p')"
	if [ -n "$new_token" ] && [ "$new_tip" != "$probe" ]; then
		fo_check "$sc" "the rebuilt chain carries a new generation" 0
	else
		fo_check "$sc" "the rebuilt chain carries a new generation" 1 \
			"after the rebuild the source's chain starts at '${new_tip:-<nothing listed>}', which carries no readable generation token distinct from the orphan's name ($probe). A rebuild that reuses a generation leaves the next incremental building on a name a dead chain also used"
	fi

	log_state "after the rebuild under test"

	# WHICH ROUTE, said loudly and recorded, not left in the console.
	#
	# Three routes now, and which one ran is a finding about the HOST rather
	# than a detail, because each says something different about whether a
	# fresh bitmap is in the image yet:
	#
	#   the retry          -- the sweep saw nothing, qemu refused the name, and
	#                         StartBackup adopted it and tried again.
	#   the census sweep   -- the sweep found it because qemu's own bitmap list
	#                         was unioned into the audit. The image still could
	#                         not see it; this is the measured steady state on
	#                         a running source.
	#   the image sweep    -- the sweep found it in the qcow2 directory with no
	#                         help from qemu, which means this host flushes a
	#                         fresh bitmap into the file.
	#
	# The census must be tested BEFORE the plain sweep: both end in "cleared
	# the source", so testing the sweep first would report every census run as
	# an image read and quietly retire the distinction this row exists for.
	# Quoted from vmsync's own output rather than paraphrased, and written to
	# the results so a later run can be compared without re-reading a
	# transcript.
	local route="" evidence=""
	if evidence="$(grep -m1 'adopting that bitmap so it can be deleted' "$RUN_LOG" 2>/dev/null)"; then
		route="the self-healing retry in StartBackup"
		log "   ROUTE: $route. The sweep after the chain drop could not see the bitmap, qemu refused the name, and vmsync adopted it and tried again -- so on this host a bitmap made during the running qemu's life is not in the image."
	elif grep_q 'do not carry yet' "$RUN_LOG" && evidence="$(grep -m1 'cleared the source' "$RUN_LOG" 2>/dev/null)"; then
		route="the sweep after the chain drop, informed by qemu's own bitmap list"
		log "   ROUTE: $route. qemu reported a bitmap its qcow2 files do not carry yet, the audit unioned that in, and the sweep cleared it -- so on this host a bitmap made during the running qemu's life is NOT in the image, and asking qemu is what found it."
	elif evidence="$(grep -m1 'cleared the source' "$RUN_LOG" 2>/dev/null)"; then
		route="the sweep after the chain drop, from the image alone"
		log "   ROUTE: $route, with qemu reporting nothing the image did not already carry -- so on this host the orphan WAS in the image and the audit could see it unaided."
	else
		route="unexplained"
		warn "neither the sweep nor the retry said anything in $RUN_LOG, so how $probe went is unexplained. The checks above still hold -- it is gone and the chain is sound -- but which code path did it is not in evidence."
	fi
	[ -n "$evidence" ] && log "     vmsync said: $(printf '%s' "$evidence" | tr -s ' ' | cut -c1-400)"
	results_row "$CSV" "$sc" route INFO "" "" "" "" "" "INFO cleared by $route"

	# THE COST OF ASKING QEMU MUST BE ANNOUNCED BEFORE IT IS PAID.
	#
	# Asking qemu marks the domain "tainted: custom-monitor" in libvirt's own
	# log, against that domain's RUN, and only restarting the guest clears it.
	# An operator who finds that mark must be able to learn from vmsync's log
	# why it is there; otherwise the first they hear of it is a support
	# question about a domain their hypervisor calls tainted. vmsync says it
	# BEFORE the call, because libvirt taints before qemu sees the command and
	# a run killed inside the call must still have left the record.
	#
	# Graded unconditionally: this stage needs a RUNNING source and stands down
	# otherwise, and on a running source the query is always attempted -- even
	# where it is then refused, which is itself a case the notice must cover.
	local taint_label="the monitor taint is announced before it is paid"
	if grep_q -- 'tainted: custom-monitor' "$RUN_LOG"; then
		fo_check "$sc" "$taint_label" 0
	else
		fo_check "$sc" "$taint_label" 1 \
			"vmsync asked qemu for $SOURCE_DOMAIN's bitmap list without saying in its own log that doing so marks the domain tainted. libvirt records that mark for the life of the domain's run and only a restart clears it, so an operator finding it has nothing from vmsync to explain it"
	fi

	# AND WHETHER ASKING QEMU IS WHAT FOUND IT.
	#
	# The route already says which code path cleared the orphan; this grades
	# the claim underneath it. On the census route the planted bitmap must
	# appear in the line reporting what qemu holds that the image does not --
	# which is the end-to-end proof that the monitor read, and not the qcow2
	# directory, is what made a live orphan findable. N/A rather than SKIP on
	# the image route: nothing is missing there, that host simply flushes a
	# fresh bitmap into the file and the census had nothing to add.
	local found_label="qemu's own list is what found the planted orphan"
	case "$route" in
	*"informed by qemu's own bitmap list"*)
		if grep_q -F -- "$probe" "$RUN_LOG" && grep_q -- 'do not carry yet' "$RUN_LOG"; then
			fo_check "$sc" "$found_label" 0
		else
			fo_check "$sc" "$found_label" 1 \
				"the route says qemu's list informed the sweep, but $RUN_LOG does not name $probe as a bitmap qemu holds that the image does not carry. One of the two is wrong, and the route is derived from the weaker evidence"
		fi
		;;
	*"from the image alone"*)
		ungraded_row "$sc" "$found_label" N/A \
			"this host wrote the fresh bitmap into the qcow2, so the image read found it unaided and asking qemu added nothing"
		;;
	*)
		ungraded_row "$sc" "$found_label" SKIP \
			"the route is \"$route\", so what found the orphan is not in evidence"
		;;
	esac

	# AND WHETHER AN EMPTY SWEEP ADMITTED IT PROVED NOTHING.
	#
	# The route is not only a finding about the host, it is also the condition
	# of another check. The retry route means the sweep after the chain drop
	# read the images, found nothing, and was wrong -- the orphan was there,
	# and the retry had to clear it. That is the one case where an empty answer
	# is not an answer: the read returns the qcow2 bitmap directory as the FILE
	# holds it, and a running qemu has not written this generation's bitmaps
	# there yet. unprovenAbsenceReport is what says so to the operator, and
	# this stage is the only place that condition is manufactured on purpose,
	# so it is the only place the warning can be checked end to end.
	#
	# Checked BOTH ways, because the wrong half of a two-sided property is the
	# half that passes by accident. On the sweep route the warning would be
	# false -- bitmaps were found and cleared, so there is no absence to doubt
	# -- and an operator told to reboot a guest to settle a question that was
	# already settled stops reading the warning at all.
	#
	# One label whichever way it reads, so two runs on different hosts are
	# diffable on a named check rather than on whichever branch each took.
	#
	# THE WARNING IS DUE EXACTLY WHEN THE AUDIT ENDED UP WITH NOTHING AND
	# COULD NOT PROVE IT, which is three observable cases and not two:
	#
	#   any sweep route      -- the audit found bitmaps, so there was no
	#                           absence to doubt and the warning must be ABSENT.
	#                           Matched on the prefix, because the route string
	#                           now also says which reader informed the sweep.
	#   nothing found, qemu
	#   answered             -- the absence IS proven, and the warning must be
	#                           ABSENT. Telling an operator to save/restore a
	#                           production guest to settle a question qemu
	#                           answered a moment ago is how a warning stops
	#                           being read.
	#   nothing found, qemu
	#   did not answer       -- the warning is DUE. Every census failure note
	#                           says the run has "only the qcow2 directory to
	#                           go on", which is what distinguishes this from
	#                           the case above.
	local unproven_label="an empty bitmap sweep admits it proves nothing"
	local unproven="" read_failed="" census_failed=""
	unproven="$(grep -m1 'proof there are none' "$RUN_LOG" 2>/dev/null || true)"
	read_failed="$(grep -m1 'disks for leftover checkpoint bitmaps after discarding' "$RUN_LOG" 2>/dev/null || true)"
	census_failed="$(grep -m1 'only the qcow2 directory to go on' "$RUN_LOG" 2>/dev/null || true)"
	case "$route" in
	"the sweep after the chain drop"*)
		if [ -n "$unproven" ]; then
			fo_check "$sc" "$unproven_label" 1 \
				"the sweep found the orphan and cleared it, yet $RUN_LOG also carries the warning that an absence could not be proven. That warning belongs to the empty-read branch alone; here it sends an operator to reboot a guest over a question this run already answered"
		else
			fo_check "$sc" "$unproven_label" 0
		fi
		;;
	*)
		if [ -n "$read_failed" ] && [ -n "$census_failed" ]; then
			# Neither reader answered, so there was no audit to draw a
			# conclusion from. Each has its own warning; grading this one on
			# it would be grading the wrong branch.
			ungraded_row "$sc" "$unproven_label" SKIP \
				"neither the image read nor qemu answered, so the run never reached the empty audit this check is about"
		elif [ -n "$census_failed" ]; then
			if [ -n "$unproven" ]; then
				fo_check "$sc" "$unproven_label" 0
				log "     vmsync said: $(printf '%s' "$unproven" | tr -s ' ' | cut -c1-400)"
			else
				fo_check "$sc" "$unproven_label" 1 \
					"the audit came back empty on a RUNNING $SOURCE_DOMAIN with qemu unavailable -- so the only reader that answered was the qcow2 directory, which cannot show $probe while this qemu holds the image -- and nothing in $RUN_LOG says that answer proves nothing. An operator reads 'no leftover checkpoint bitmaps' as 'there are none'"
			fi
		elif [ -n "$unproven" ]; then
			fo_check "$sc" "$unproven_label" 1 \
				"qemu answered and the audit came back empty, yet $RUN_LOG still says the absence cannot be proven. It can: qemu's own list covered every disk. Sending an operator to save/restore a production guest to settle a question that was just settled is how a warning stops being read"
		else
			fo_check "$sc" "$unproven_label" 0
		fi
		;;
	esac

	# --- and the pair still works -------------------------------------------
	#
	# A rebuild that clears the orphan and leaves an unusable chain has fixed
	# nothing. The sync after it must be INCREMENTAL, which is only true if
	# -reinit left a checkpoint the next run can carry on from.
	# -verify=fast on this run rather than a fourth one, and it is the ONLY
	# check here that speaks about data.
	#
	# Everything above establishes that the bitmap went and that the metadata is
	# consistent. A replication tool can get both right and still have copied
	# the wrong bytes, and that is the outcome worth testing: if adopting and
	# deleting had disturbed the tracking that survives it, this incremental
	# would copy too little and the replica would be silently stale. Reading it
	# back and comparing against the source is what finds that. fast stops at
	# the first differing range, which is the whole question -- whether there is
	# a difference, not a census of them -- and a clean result means it compared
	# the entire image.
	#
	# NOT qemu-img check, which was tried here and removed. It needs the domain
	# down, so running it means shutting down the very thing whose LIVE
	# behaviour is under test: the shutdown flushes the bitmaps and closes the
	# image cleanly, so what comes back describes the state after a clean close
	# rather than the state the live operation produced. And it would answer the
	# wrong question anyway -- it validates refcounts and cluster allocation,
	# and an image whose bitmap has quietly lost dirty bits passes it and then
	# under-copies. A check that cannot fail for the reason you care about is
	# worse than no check, because it reads as reassurance.
	#
	# What this still does NOT establish: that the tracking is right for every
	# future interval, only for this one. Over-copying would also pass, which is
	# the safe direction.
	bench_sync "$sc" after -verify=fast
	# The LOG decides this one and the exit code decides the next, because the
	# two now share a run: a verify mismatch exits non-zero, and reading the
	# exit code here as well would report "the sync was not incremental" about a
	# sync that was perfectly incremental and then found a difference. Two
	# findings, two checks.
	if grep -q 'starting incremental pull backup' "$RUN_LOG" 2>/dev/null; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the sync after it is incremental" "$fo_ok" \
		"the log does not say it started an incremental pull backup -- so -reinit cleared the orphan but did not leave a chain the next run could carry on from. $(log_reason "$RUN_LOG")"
	if [ "$RUN_RC" = 0 ]; then fo_ok=0; else fo_ok=1; fi
	fo_check "$sc" "the replica still matches the source" "$fo_ok" \
		"-verify=fast exited $RUN_RC after the orphan was cleared and the chain rebuilt. The bitmap surgery is between the source's data and this comparison, so a mismatch here is the serious outcome: the replica no longer holds what the source holds. $(log_reason "$RUN_LOG")"

	orphan_cleanup
	unset -f orphan_cleanup

	reinit_missing_bitmap "$sc"
	return 0
}

stage_generation() {
	log "=== Stage 26: a rebuilt chain is a new generation, and the old one's leftovers are reported ==="
	local sc=generation

	# WHAT THIS STAGE IS FOR, and why stage 23 does not already cover it.
	#
	# Stage 23 proves a -reinit CLEARS a dead generation's orphan. These are
	# the three things that happen when it is NOT cleared, which is the
	# ordinary case on a running source: nothing collides any more, so nothing
	# fails, and the only way anybody finds out is that every sync says so.
	#
	#   1. a chain's names carry a generation token at all;
	#   2. an ordinary sync REPORTS a dead generation's bitmaps, naming the
	#      generation and leaving them alone -- clearing is an explicit verb;
	#   3. an incremental whose target records ANOTHER generation's checkpoint
	#      is refused, which is the defect this whole design exists to close:
	#      before the token both names were spelled vmsync-cpt-000001, the
	#      chain check passed, and a delta landed on a half-written replica.
	#
	# Point 3 is checked by writing the stale name onto the target by hand.
	# Reaching that state for real needs a full copy to die mid-flight and the
	# chain to be rebuilt afterwards; the metadata it would leave is one field,
	# and leftoverBitmapReport's own tests cover the wording. What cannot be
	# faked is whether the ENGINE refuses on it, which is what this runs.

	if [ "$DRY_RUN" = yes ]; then
		log "   (would plant a dead generation's bitmap on $SOURCE_DOMAIN and sync over it)"
		fo_check "$sc" "the chain carries a generation token" 0
		fo_check "$sc" "an ordinary sync succeeds with a dead generation's bitmap present" 0
		fo_check "$sc" "the image-only report cannot see a bitmap only qemu holds" 0
		fo_check "$sc" "an ordinary sync does not clear it" 0
		fo_check "$sc" "an incremental against another generation is refused" 0
		# 26e's two rows. Mirrored here deliberately: stage_verdict is awk over
		# the CSV, so a row that exists only in a live run moves the
		# denominator between --dry-run and a real one -- the failure
		# ungraded_row's own comment exists for. Every stand-down path in 26e
		# writes both of these too, for the same reason.
		fo_check "$sc" "stopping the source puts the dead generation's bitmap in the image" 0
		fo_check "$sc" "the dead generation is named in the report once it is in the image" 0
		return 0
	fi

	if [ -z "${SOURCE_HOST:-}" ] || [ -z "${TAMPER_DISK_DEV:-}" ]; then
		warn "SKIP stage 26: needs SOURCE_HOST and TAMPER_DISK_DEV in $CONF -- it plants a bitmap in the source's own image."
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP SOURCE_HOST/TAMPER_DISK_DEV unset"
		return 0
	fi
	if [ "$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)" != running ]; then
		warn "SKIP stage 26: $SOURCE_DOMAIN is not running, and the case this stage is about is the one where the bitmap cannot be removed. Start it and re-run."
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP source not running"
		return 0
	fi

	local active
	active="$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$TAMPER_DISK_DEV")" || true
	if [ -z "$active" ]; then
		warn "SKIP stage 26: could not resolve $SOURCE_DOMAIN's active path for dev='$TAMPER_DISK_DEV'."
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP source disk path unresolved"
		return 0
	fi

	# A generation that is obviously not this chain's, and obviously not a
	# real mint: a date in the past and a word where the random half goes, so
	# anything this stage leaves behind is unmistakable. The number is far
	# outside the range a chain counts into, so it cannot be confused with a
	# live checkpoint even before the token is read.
	local dead_token=2509010000-f00d
	local probe="vmsync-cpt-${dead_token}-098001"
	local stale="vmsync-cpt-${dead_token}-000001"

	PROBE_ACTIVE="$active"
	PROBE_NAME="$probe"
	PROBE_XML="$RUN_DIR/${sc}.checkpoint.xml"
	write_probe_fixture

	stage_cleanup_generation() {
		local held
		# THE DOMAIN HAS TO BE UP, and since 26e power-cycles it that is no
		# longer a given. Both oracles go through checkpoint-create and the
		# removal through checkpoint-delete, and libvirt refuses both on an
		# inactive domain -- so against a source that did not come back this
		# function would ask questions nothing can answer and then report
		# success. Said loudly instead, with the by-hand recipe, because after
		# 26e the leftover is in the image as well as in qemu and therefore
		# survives reboots.
		if [ "$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)" != running ]; then
			warn "stage 26 cannot clear $probe: $SOURCE_DOMAIN is not running, and both the existence oracle and the adoption need a live domain. Start it and clear the leftover with 'virsh -c $SOURCE_URI checkpoint-create $SOURCE_DOMAIN --xmlfile $PROBE_XML.adopt --redefine' then 'virsh -c $SOURCE_URI checkpoint-delete $SOURCE_DOMAIN --checkpointname $probe'; or, with the domain down, 'qemu-img bitmap --remove -f qcow2 $active $probe'."
			results_row "$CSV" "$sc" cleanup 1 "" "" "" "" "" "FAIL left $probe behind, source not running"
			return 0
		fi
		# Three-way, and the guard has to read it that way. `cp_listed ||
		# qemu_holds_probe` made an INCONCLUSIVE oracle (2) falsify the
		# condition, so the whole cleanup was skipped and nothing was said --
		# a silent leave-behind, which is the error direction probe_gone was
		# written to prevent, reintroduced through the guard instead of the
		# body. An unanswered question now leads to an attempt.
		qemu_holds_probe && held=0 || held=$?
		if cp_listed "$probe" || [ "$held" != 1 ]; then
			if adopt_and_delete && probe_gone; then
				log "   cleanup: $probe is gone"
				return 0
			fi
			warn "stage 26 may have LEFT $probe ON $SOURCE_DOMAIN -- the adoption either failed or could not be confirmed gone afterwards. Nothing will use it and nothing removes it on its own, so it is space in the qcow2 until somebody clears it -- and because every chain mints its own generation, no later sync will collide with it or fail over it. Clear it with 'virsh -c $SOURCE_URI checkpoint-create $SOURCE_DOMAIN --xmlfile $PROBE_XML.adopt --redefine' then 'virsh -c $SOURCE_URI checkpoint-delete $SOURCE_DOMAIN --checkpointname $probe', or shut the domain down and 'qemu-img bitmap --remove -f qcow2 $active $probe'."
			results_row "$CSV" "$sc" cleanup 1 "" "" "" "" "" "FAIL left $probe behind"
		fi
		return 0
	}

	# --- 26a. a live chain, and its names carry a generation ----------------
	#
	# The seed is a -reinit for the same reason stage 23's is: a plain FULL sync
	# refuses to overwrite a target disk that already exists, and in stage order
	# this stage runs after ones that leave a complete replica behind -- so a
	# plain seed stands the whole stage down and its result goes unmeasured.
	# Safe here because the orphan is planted AFTER this sync, not before: a
	# reinit at this point has nothing of this stage's fixture to clear.
	log_state "before seeding"
	bench_sync "$sc" baseline -reinit
	if ! bench_sync_ok; then
		warn "SKIP $sc: the seeding sync failed (exit ${RUN_RC:-0}), so there is no chain to read a generation from. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP seeding sync failed"
		return 0
	fi

	local tip live_token
	tip="$(virsh_uri "$SOURCE_URI" checkpoint-list "$SOURCE_DOMAIN" --name 2>/dev/null | grep '^vmsync-cpt-' | head -1 || true)"
	live_token="$(printf '%s' "$tip" | sed -n 's/^vmsync-cpt-\([0-9]\{10\}-[0-9a-f]\{4\}\)-[0-9]\{1,\}$/\1/p')"
	if [ -n "$live_token" ]; then
		fo_check "$sc" "the chain carries a generation token" 0
	else
		fo_check "$sc" "the chain carries a generation token" 1 \
			"the source's chain tip is '${tip:-<nothing listed>}', which carries no generation token. Everything below reads that token to tell this chain from a dead one, and nothing downstream can tell two generations apart without it"
		stage_cleanup_generation
		return 0
	fi
	log "   the live chain is generation $live_token (tip $tip)"

	# --- 26b. plant a dead generation's bitmap ------------------------------
	#
	# Created as a checkpoint and then stripped of its metadata: the documented
	# orphan factory, and the one stage 22 proved can be undone again. Same
	# planter as stage 23, so the two stages cannot drift into producing
	# different fixtures and calling them the same thing -- and its verdict
	# says which of six things went wrong, rather than blaming the host for
	# all of them.
	if ! plant_orphan; then
		warn "SKIP $sc: $PLANT_REASON"
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP $PLANT_VERDICT"
		stage_cleanup_generation
		return 0
	fi
	log_state "with a dead generation's bitmap planted"

	# --- 26c. an ordinary sync reports it, succeeds, and leaves it alone ----
	#
	# All three in one run, because they are one claim: the leak is now silent
	# unless the report speaks, and the report is on the ordinary path.
	bench_sync "$sc" report
	local rc_report="${RUN_RC:-0}" log_report="$RUN_LOG"

	if [ "$rc_report" = 0 ]; then
		fo_check "$sc" "an ordinary sync succeeds with a dead generation's bitmap present" 0
	else
		fo_check "$sc" "an ordinary sync succeeds with a dead generation's bitmap present" 1 \
			"exit $rc_report. A leftover from a dead generation cannot collide with the names this chain mints, so it must not stop a sync -- if this failed, something is still treating an orphan as an obstacle. $(log_reason "$log_report")"
	fi

	# AND IT CANNOT SEE THE ORPHAN YET -- asserted as a pass, not left as a
	# standing failure.
	#
	# vmsync's per-sync report reads the qcow2 bitmap directory ON DISK
	# (cmd/vmsync/main.go -> leftoverCheckpointBitmaps -> qemu-img info), and a
	# bitmap qemu made during its own process life is not in that directory
	# yet. The orphan planted above is therefore invisible to it, which is
	# finding 3.11 of docs/design/orphan-bitmap-adoption.md and is BY DESIGN:
	# the QMP census that can see it is wired to the -reinit path alone, so a
	# pair that never reinits is never marked custom-monitor.
	#
	# This was spelled as a FAIL of "the dead generation is named in the
	# report" and could not pass; three hardware runs duly failed it
	# (2026-11-03, 2026-11-04, 2026-11-07). A row that can only fail teaches a
	# reader to skip it. Spelled this way it carries the same fact and moves
	# when the FACT moves: a build that names an in-memory-only bitmap here has
	# gained a reader it did not have, and that is worth a failure of its own.
	#
	# 26e below measures the other half -- that once the bitmap IS in the
	# image, the report names it. Keeping both is the point: asserting only
	# 26e's half would let a reader diff a 4-of-5 run against a 5-of-5 one and
	# read the newly passing row as the GAP having closed.
	if grep -q -- "$probe" "$log_report" 2>/dev/null; then
		fo_check "$sc" "the image-only report cannot see a bitmap only qemu holds" 1 \
			"$log_report names $probe, which at that moment existed only in qemu's memory -- plant_orphan's own oracle had just confirmed qemu held it, and nothing had flushed it to $active. If vmsync can now see such a bitmap on the ordinary sync path it has gained a reader it did not have: finding 3.11 is closed, this check is the wrong shape, and 26e's measurement is redundant rather than wrong. See $log_report"
	else
		fo_check "$sc" "the image-only report cannot see a bitmap only qemu holds" 0
	fi

	# AND NOT CLEARED. Removing one needs the domain down or an adoption
	# through libvirt, and an ordinary sync doing that unasked is the trade
	# this design refuses to make.
	#
	# Three-way, like stage 23's own reading of this oracle: an inconclusive
	# answer recorded as a FAIL would accuse the sync of clearing a bitmap on
	# the strength of a question that was never answered.
	local still_held
	qemu_holds_probe && still_held=0 || still_held=$?
	case "$still_held" in
	0)
		fo_check "$sc" "an ordinary sync does not clear it" 0
		;;
	1)
		fo_check "$sc" "an ordinary sync does not clear it" 1 \
			"qemu no longer holds $probe after an ordinary sync, so the sync cleared a bitmap nobody asked it to. Clearing is an explicit verb (-reinit, stage 23); a sync that does it unasked can also do it to a bitmap it misread"
		;;
	*)
		results_row "$CSV" "$sc" an_ordinary_sync_does_not_clear_it SKIP "" "" "" "" "" "SKIP existence probe inconclusive"
		log "   SKIP: the existence probe could not answer whether qemu still holds $probe, so this run cannot say whether the sync left it alone"
		;;
	esac

	# --- 26d. an incremental against another generation is refused ----------
	#
	# THE DEFECT THIS WHOLE DESIGN CLOSES. The target records a checkpoint
	# from a chain that no longer exists; before generation tokens both names
	# were spelled vmsync-cpt-000001, so checkpointChainConsistent compared
	# them equal and a delta landed on a replica no bitmap described.
	local saved_meta=""
	saved_meta="$(vmsync_meta_set_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint "$stale")" || saved_meta=""
	if [ -z "$saved_meta" ]; then
		log "   SKIP: could not write a foreign generation's checkpoint onto $TARGET_DOMAIN by hand, so the refusal cannot be observed"
		results_row "$CSV" "$sc" an_incremental_against_another_generation_is_refused SKIP "" "" "" "" "" "SKIP could not set last_checkpoint"
	else
		bench_sync "$sc" stale-parent
		local rc_stale="${RUN_RC:-0}" log_stale="$RUN_LOG"
		# Restored before anything else reads it: a target left recording a
		# checkpoint the source does not have refuses every later sync.
		vmsync_meta_restore "$TARGET_URI" "$TARGET_DOMAIN" "$saved_meta"

		if [ "$rc_stale" != 0 ] && grep -q 'generation' "$log_stale" 2>/dev/null &&
			grep -q "$dead_token" "$log_stale" 2>/dev/null; then
			fo_check "$sc" "an incremental against another generation is refused" 0
		else
			fo_check "$sc" "an incremental against another generation is refused" 1 \
				"exit $rc_stale against a target recording $stale while the source's chain is generation $live_token. A run that proceeds here applies a delta to a replica that no bitmap on the source describes, and reports success -- and a run that refuses without naming the generations leaves an operator comparing two thirty-three-character names by eye. See $log_stale"
		fi
	fi

	# --- 26e. and once the bitmap IS in the image, the report names it ------
	#
	# THE OTHER HALF OF 26c's BLINDNESS. 26c measured that the per-sync report
	# cannot see a bitmap qemu is still holding; this measures whether it names
	# one that has REACHED the image, which is the report's actual capability
	# and the thing an operator's space leak turns on.
	#
	# WHAT MOVES IT: the qemu process ending. Measured on npftest 2026-11-08,
	# libvirt 12.0.0 / qemu 10.2.2, on a throwaway domain -- invisible to
	# qemu-img for the whole life of the qemu that made it; present with
	# flags=['auto'] once the domain had stopped; present with
	# flags=['in-use','auto'] once it had been started again, because qemu
	# reloads a persistent bitmap when it reopens the image. The same answer
	# whether libvirt's checkpoint metadata was still there across the stop or
	# had already been stripped -- which is what tells `start` apart from the
	# `restore` this repo measured NOT reloading one.
	#
	# That reload is what keeps 26c's third check honest rather than making it
	# a liar: qemu holds the name again afterwards, so the oracle still answers
	# "held" and the cleanup below can still adopt and delete the leftover.
	#
	# A REAL INTERVENTION, gated by the knob that already authorises exactly
	# this -- PROBE_MAY_STOP_SOURCE, which settle_stopped and sweep_offline
	# already read. One knob and not a second: the operator decision is
	# identical ("this harness may power-cycle your source domain") and two
	# names meaning the same thing drift apart. What IS different from stages
	# 22 and 23 is that there the stop is recovery and no verdict depends on
	# it, while here the restart is on the critical path -- which is why 26c
	# keeps the unperturbed measurement and this row says in its own label
	# that it was graded after a deliberate flush.
	#
	# IT NEVER DESTROYS THE SOURCE. Stage 11's precedent, not stage 7's: this
	# is the domain standing in for production, and a destroy would also risk
	# leaving the live chain's own bitmap unflushed or in-use, which libvirt
	# refuses the next incremental over outright -- a bitmap must be
	# persistent, recording and not inconsistent in every layer where it
	# appears. A shutdown that times out stands the measurement down instead.
	#
	# A GUEST WITH NO OS CANNOT BE MEASURED HERE AT ALL, and that is recorded
	# rather than worked around: an ACPI power button needs something inside
	# the guest to honour it. npftest's own fixture has a 196 KiB disk and no
	# channel of any kind, so seven requests over 90s left it running -- which
	# is why this check stands down there and is only exercisable against a
	# fixture with a real OS.
	local flush_check="the dead generation is named in the report once it is in the image"
	local flush_hinge="stopping the source puts the dead generation's bitmap in the image"

	# BOTH rows on every path out. stage_verdict is awk over the CSV, so a
	# check that returns without leaving a row is indistinguishable from one
	# that was never in the suite -- the denominator simply moves. Used only
	# BEFORE the hinge has a verdict of its own; after that only the flush row
	# is still owed.
	generation_flush_stood_down() {
		ungraded_row "$sc" "$flush_hinge" SKIP "$1"
		ungraded_row "$sc" "$flush_check" SKIP "$1"
	}

	if [ "${PROBE_MAY_STOP_SOURCE:-no}" != yes ]; then
		generation_flush_stood_down "26c has just measured that the report cannot see a bitmap qemu made during its own life; proving it CAN name one needs the bitmap flushed into $active, and what flushes it is the qemu process ending. Re-run with PROBE_MAY_STOP_SOURCE=yes to have this stage stop $SOURCE_DOMAIN and start it again, or do it by hand: 'virsh -c $SOURCE_URI shutdown $SOURCE_DOMAIN', wait for it to reach shut off, then 'virsh -c $SOURCE_URI start $SOURCE_DOMAIN'"
		stage_cleanup_generation
		return 0
	fi

	# A transient domain ceases to exist the moment it stops, so stopping it to
	# flush the bitmap would destroy the fixture outright and leave nothing to
	# start again. Asked before anything is stopped rather than discovered
	# afterwards. virsh_uri forces LC_ALL=C, so the field name is English here
	# whatever the daemon's locale.
	if ! virsh_uri "$SOURCE_URI" dominfo "$SOURCE_DOMAIN" 2>/dev/null |
		grep_q -E '^Persistent:[[:space:]]+yes'; then
		generation_flush_stood_down "$SOURCE_DOMAIN is not a persistent domain, or its dominfo could not be read. A transient domain ceases to exist when it stops, so stopping it to flush the bitmap would destroy this stage's own fixture and leave nothing to start again"
		stage_cleanup_generation
		return 0
	fi

	# Puts the source back on every way out, including a signal. bench.sh traps
	# INT/TERM into a flag that RETURNS through the stage, so a Ctrl-C inside
	# graceful_shutdown's poll must not leave the source powered off for every
	# later stage in the run. EXIT rather than RETURN for the reason stage 11's
	# invert_cleanup gives, and cleared by hand once the domain is back.
	generation_restore_source() {
		[ "${GENERATION_STOPPED_SOURCE:-no}" = yes ] || return 0
		GENERATION_STOPPED_SOURCE=no
		local rc=0
		wait_for_domain_ready "$SOURCE_URI" "$SOURCE_DOMAIN" \
			"$SOURCE_READY_WAIT_SECONDS" "source $SOURCE_DOMAIN" || rc=$?
		case "$rc" in
		0) ;;
		2) warn "stage 26: $STARTUP_WHY" ;;
		*) warn "stage 26 could not bring $SOURCE_DOMAIN back up, and every later stage in this run syncs that source: $STARTUP_WHY Start it by hand with 'virsh -c $SOURCE_URI start $SOURCE_DOMAIN'." ;;
		esac
		return "$rc"
	}

	log "   26e: stopping $SOURCE_DOMAIN to flush $probe into $active, then starting it again"
	GENERATION_STOPPED_SOURCE=yes
	trap 'generation_restore_source || true' EXIT

	if ! graceful_shutdown "$SOURCE_URI" "$SOURCE_DOMAIN" \
		"$SOURCE_SHUTDOWN_WAIT_SECONDS" "source $SOURCE_DOMAIN"; then
		generation_flush_stood_down "$SOURCE_DOMAIN did not reach shut off within ${SHUTDOWN_WAITED}s despite ${SHUTDOWN_ATTEMPTS} shutdown request(s), so nothing flushed the bitmap -- and this stage will not destroy the source to force it. A guest with nothing listening for an ACPI power button cannot be stopped this way at all. Raise SOURCE_SHUTDOWN_WAIT_SECONDS if this guest is legitimately slow to stop"
		generation_restore_source || true
		trap - EXIT
		stage_cleanup_generation
		return 0
	fi

	# THE HINGE, and the one read in this stage that nothing holds the image
	# during. If the orphan is not in the file with the domain off then the
	# premise does not hold on this host -- qemu wrote nothing on its way out
	# -- and grading the report against it would charge vmsync for a qemu's
	# behaviour. Its own row, because three verdicts are conditioned on it.
	log "     bitmaps with $SOURCE_DOMAIN SHUT OFF: $(raw_bitmaps)"
	if bitmap_present "$probe"; then
		fo_check "$sc" "$flush_hinge" 0
	else
		fo_check "$sc" "$flush_hinge" 1 \
			"$probe is not in $active with $SOURCE_DOMAIN shut off, and a clean stop is exactly when qemu writes a persistent bitmap there. So either the bitmap was never persistent, or this qemu does not store one on exit -- and nothing downstream can be graded against an image that never carried it"
		ungraded_row "$sc" "$flush_check" SKIP "the bitmap never reached $active, so there is nothing in the image for the report to name and this would be grading vmsync on a qemu that wrote nothing"
		generation_restore_source || true
		trap - EXIT
		stage_cleanup_generation
		return 0
	fi

	local ready_rc=0
	generation_restore_source || ready_rc=$?
	trap - EXIT
	if [ "$ready_rc" = 1 ] || { [ "$ready_rc" = 2 ] && [ "${STARTUP_STATE:-}" != running ]; }; then
		ungraded_row "$sc" "$flush_check" SKIP "$SOURCE_DOMAIN did not come back, so there is no sync to read a report from: $STARTUP_WHY"
		stage_cleanup_generation
		return 0
	fi
	if [ "$ready_rc" = 2 ]; then
		# Deliberately NOT a stand-down: this check reads the IMAGE, not the
		# guest. What an unproven-ready guest costs is the sync's own
		# filesystem freeze, which vmsync reports as a crash-consistent copy
		# and still exits 0 -- and nothing in this stage reads data.
		log "   26e: carrying on with readiness unproven, because this check reads the image rather than the guest -- $STARTUP_WHY"
	fi

	# `virsh start` applies the PERSISTENT definition, which need not name the
	# file the live one did. Everything below quotes $active, and so does the
	# cleanup's by-hand recipe, so a path that moved under the restart would
	# have this stage describing an image that never carried the orphan.
	local active_after=""
	active_after="$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$TAMPER_DISK_DEV")" || true
	if [ "$active_after" != "$active" ]; then
		ungraded_row "$sc" "$flush_check" SKIP "$SOURCE_DOMAIN's $TAMPER_DISK_DEV came back as '${active_after:-<unreadable>}' rather than '$active': a start applies the persistent definition, so the restart adopted a different image and nothing here would be reading the one the bitmap was flushed into"
		stage_cleanup_generation
		return 0
	fi

	bench_sync "$sc" flushed
	local rc_flush="${RUN_RC:-0}" log_flush="$RUN_LOG"
	if [ "$rc_flush" != 0 ]; then
		ungraded_row "$sc" "$flush_check" SKIP "the sync after the restart exited $rc_flush, so the report it would have carried was never produced. $(log_reason "$log_flush")"
	# THREE greps, each carrying its own weight: the header says an orphan was
	# reported at all, the full name says it was THIS bitmap rather than any
	# bitmap the restart made visible, and the generation clause -- quoted from
	# the report's own rendering -- says it was ATTRIBUTED and not merely
	# counted. The token alone is too loose: it is a substring of both names
	# this stage mints.
	elif grep -q 'no libvirt checkpoint accounts for' "$log_flush" 2>/dev/null &&
		grep -q -- "$probe" "$log_flush" 2>/dev/null &&
		grep -q -- "from generation $dead_token" "$log_flush" 2>/dev/null; then
		fo_check "$sc" "$flush_check" 0
	else
		fo_check "$sc" "$flush_check" 1 \
			"$probe is in $active and $SOURCE_DOMAIN has been restarted, so the report had everything it needed and $log_flush still does not carry all three of 'no libvirt checkpoint accounts for', '$probe' and 'from generation $dead_token'. Nothing else in vmsync mentions such a bitmap -- virsh checkpoint-list cannot see it and no sync fails over it -- so a report that omits it means the leak is invisible"
	fi

	stage_cleanup_generation
	unset -f stage_cleanup_generation generation_flush_stood_down generation_restore_source
	return 0
}

stage_qmp_census() {
	log "=== Stage 27: PROBE -- can vmsync ask qemu for its bitmap list, and what does it cost? ==="
	local sc=qmp-census
	local fo_ok=0

	# A PROBE, like stage 22, and for the same reason: every check here asks the
	# PLATFORM a question whose answer decides whether a design is available on
	# this host, rather than grading vmsync. A FAIL is this libvirt and this
	# qemu answering differently from the host the design was measured on, and
	# the right response is to read the row rather than to look for a bug.
	#
	# What it establishes, and why a unit test cannot. pkg/unsupportedqmp parses
	# query-named-block-nodes and maps its nodes onto the disks vmsync manages;
	# every branch of that is unit-tested against a captured reply with an
	# injected query, so what remains unproven is everything about the real
	# thing: that this libvirt will pass the command through at all, that the
	# reply still carries the three fields the mapping depends on, that it still
	# reports a bitmap the image cannot show, that a read-only connection really
	# is refused, and what the taint actually costs. Those are host facts. They
	# are also exactly the facts that would change silently under a libvirt
	# upgrade, which is the stated risk of an unsupported interface.
	#
	# READ-ONLY, apart from one seeding sync. It plants nothing and deletes
	# nothing: the LIVE chain's own bitmap is already a bitmap qemu holds and
	# the image does not carry, which is the premise the census exists for, so
	# there is no fixture to build and nothing to clean up afterwards. That is
	# deliberate -- stages 22 and 23 both manufacture an orphan and both have to
	# unwind it, and a stage that cannot leave a mess is a stage that cannot
	# leave one behind on a failure either.
	if [ "$DRY_RUN" = yes ]; then
		log "   SKIP (dry run)"
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP dry run"
		return 0
	fi
	if [ -z "${SOURCE_HOST:-}" ] || [ -z "${TAMPER_DISK_DEV:-}" ]; then
		warn "SKIP stage 27: needs SOURCE_HOST and TAMPER_DISK_DEV in $CONF -- it compares qemu's bitmap list against the source's own image file."
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP SOURCE_HOST/TAMPER_DISK_DEV unset"
		return 0
	fi
	if [ "$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN")" != "running" ]; then
		warn "SKIP stage 27: $SOURCE_DOMAIN is not running, and every question here is about what qemu holds while it has the image open. Start it and re-run."
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP source not running"
		return 0
	fi

	local active
	active="$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$TAMPER_DISK_DEV")" || true
	if [ -z "$active" ]; then
		warn "SKIP stage 27: could not resolve $SOURCE_DOMAIN's active path for dev='$TAMPER_DISK_DEV'."
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP source disk path unresolved"
		return 0
	fi
	PROBE_ACTIVE="$active"
	log "   probing against $SOURCE_DOMAIN dev=$TAMPER_DISK_DEV path=$active on $SOURCE_HOST"

	# A chain to look at. Seeded with -reinit for the reason stages 23 and 26
	# are: a plain full sync refuses to overwrite a target disk that already
	# exists, and in stage order this runs after stages that leave a complete
	# replica, so a plain seed would stand the whole stage down.
	bench_sync "$sc" seed -reinit
	if ! bench_sync_ok; then
		warn "SKIP stage 27: the seeding sync failed (exit ${RUN_RC:-0}), so there is no live checkpoint whose bitmap qemu would be holding. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP seeding sync failed"
		return 0
	fi

	local live
	live="$(virsh_uri "$SOURCE_URI" checkpoint-list "$SOURCE_DOMAIN" --name 2>/dev/null | grep '^vmsync-cpt-' | head -1 || true)"
	if [ -z "$live" ]; then
		warn "SKIP stage 27: the seeding sync left no vmsync checkpoint on $SOURCE_DOMAIN, so there is no bitmap qemu should be holding."
		results_row "$CSV" "$sc" stood-down "" "" "" "" "" "" "SKIP no live checkpoint"
		return 0
	fi
	log "   the live chain's tip is $live"

	# --- 27a. does the monitor answer at all? -------------------------------
	#
	# The gate. Everything below reads this one reply, so a host that will not
	# pass the command through has nothing further to be asked -- and that is a
	# finding, not an error: it is the case pkg/unsupportedqmp degrades to a
	# warning for, and a pair on such a host keeps the image read alone.
	local reply
	reply="$(virsh_uri "$SOURCE_URI" qemu-monitor-command "$SOURCE_DOMAIN" \
		'{"execute":"query-named-block-nodes"}' 2>&1)" || true
	log "   EVIDENCE monitor reply: $(printf '%s' "$reply" | tr -s ' \n' ' ' | cut -c1-300)"

	case "$reply" in
	*'"return"'*)
		fo_check "$sc" "the monitor answers the bitmap query" 0
		;;
	*)
		fo_check "$sc" "the monitor answers the bitmap query" 1 \
			"virsh qemu-monitor-command on $SOURCE_DOMAIN did not return a QMP reply with a 'return' key: $(printf '%s' "$reply" | tr -s ' \n' ' ' | cut -c1-200). On this host vmsync's bitmap census is unavailable and every sync falls back to the qcow2 directory alone, which cannot show a bitmap made during the running qemu's life"
		for lbl in \
			"the reply keys each disk by its file path" \
			"the bitmaps sit on the qcow2 node" \
			"qemu reports a bitmap the image does not carry"
		do
			ungraded_row "$sc" "$lbl" SKIP "the monitor did not answer, so there is no reply to read"
		done
		stage_qmp_census_readonly_and_taint "$sc"
		[ "$fo_ok" = 0 ] || return 1
		return 0
		;;
	esac

	# --- 27b. the mapping key ----------------------------------------------
	#
	# vmsync ties a node to a disk by the node's `file` field against the disk's
	# own source path, and by nothing else -- never the node name, whose number
	# does NOT follow disk order (measured: libvirt-1-format was vdb and
	# libvirt-2-format was vda on a two-disk domain). If this field ever stops
	# being the disk's path, the mapping silently claims nothing, which the
	# census reports as an unplaceable node rather than as an absence.
	if printf '%s' "$reply" | tr -d ' \n' | grep_q -F -- "\"file\":\"$active\""; then
		fo_check "$sc" "the reply keys each disk by its file path" 0
	else
		fo_check "$sc" "the reply keys each disk by its file path" 1 \
			"no block node in the reply carries \"file\":\"$active\", which is the only key vmsync maps a node to a disk by. Without it the census can place nothing and reports every bitmap as belonging to a file it does not manage"
	fi

	# --- 27c. which node carries the bitmaps -------------------------------
	#
	# The format node, never the protocol child. They report the SAME file
	# path, so a mapping keyed on the path alone sees two nodes per disk; what
	# makes it single-valued is that only the qcow2 node carries bitmaps. A
	# host where the protocol node carried them too would make the census
	# double-count, which adoptionPlan turns into an adoption XML naming one
	# target device twice.
	local fmt_has prot_has
	fmt_has="$(printf '%s' "$reply" | tr -d ' \n' | grep -o '"drv":"qcow2"[^}]*"dirty-bitmaps":\[' | wc -l)"
	prot_has="$(printf '%s' "$reply" | tr -d ' \n' | grep -o '"drv":"file"[^}]*"dirty-bitmaps":\[{' | wc -l)"
	if [ "${fmt_has:-0}" -ge 1 ] && [ "${prot_has:-0}" = 0 ]; then
		fo_check "$sc" "the bitmaps sit on the qcow2 node" 0
	else
		fo_check "$sc" "the bitmaps sit on the qcow2 node" 1 \
			"qcow2 nodes carrying bitmaps: ${fmt_has:-0}; protocol nodes carrying bitmaps: ${prot_has:-0}. vmsync expects bitmaps on the format node only -- the protocol child reports the same file path, so bitmaps on both would be counted twice for one disk and the adoption XML would name its target device twice"
	fi

	# --- 27d. THE PREMISE --------------------------------------------------
	#
	# The reason the whole unsupported route exists, asserted directly instead
	# of inferred from stage 23 clearing something. qemu must report the live
	# chain's bitmap and `qemu-img` must NOT: that gap is what the image read
	# cannot cross, and it is what makes an orphan on a running source
	# invisible without asking qemu.
	#
	# A host that reports it in BOTH is not broken -- it flushes a fresh bitmap
	# into the file -- but it is a different host from the one this design was
	# measured on, and the census is then redundant rather than load-bearing.
	# Recorded as a FAIL so the difference is not lost, with the row saying so.
	local in_qemu=no in_image=no
	printf '%s' "$reply" | tr -d ' \n' | grep_q -F -- "\"name\":\"$live\"" && in_qemu=yes
	case " $(raw_bitmaps) " in
	*" $live "*) in_image=yes ;;
	esac
	log "   EVIDENCE $live: held by qemu=$in_qemu, in the qcow2 directory=$in_image"

	if [ "$in_qemu" = yes ] && [ "$in_image" = no ]; then
		fo_check "$sc" "qemu reports a bitmap the image does not carry" 0
	elif [ "$in_qemu" = no ]; then
		fo_check "$sc" "qemu reports a bitmap the image does not carry" 1 \
			"qemu does not report $live, which libvirt lists as a live checkpoint on $SOURCE_DOMAIN. The census would then add nothing to the image read and an orphan made during the running qemu's life stays invisible -- the state finding 3.11 describes"
	else
		fo_check "$sc" "qemu reports a bitmap the image does not carry" 1 \
			"$live is in BOTH qemu's list and the qcow2 directory, so on this host a fresh bitmap reaches the file while qemu still holds the image. Nothing is broken and the clearing still works -- but the census is redundant here rather than load-bearing, and this host cannot demonstrate the gap the route was built for"
	fi

	stage_qmp_census_readonly_and_taint "$sc"

	[ "$fo_ok" = 0 ] || return 1
	return 0
}

# The two cost-and-safety checks, shared by the answering and non-answering
# paths above: whichever way the monitor replied, a read-only connection must
# still be refused and the taint must still be accounted for.
stage_qmp_census_readonly_and_taint() {
	local sc="$1"

	# --- 27e. the refusal the non-fatal path rests on ----------------------
	#
	# vmsync opens a read-write connection, so it never meets this itself --
	# but an operator running the same query by hand with `virsh -r` does, and
	# pkg/unsupportedqmp degrades to a warning quoting libvirt verbatim when it
	# happens. The refusal is in the public wrapper, before any driver
	# dispatch, which is why no ACL setting re-enables it and why it taints
	# nothing. Asserted because "a read-only connection is refused" is a claim
	# the code's own comments make.
	local ro_out ro_rc
	ro_out="$(virsh -c "$SOURCE_URI" -r qemu-monitor-command "$SOURCE_DOMAIN" \
		'{"execute":"query-named-block-nodes"}' 2>&1)" && ro_rc=0 || ro_rc=$?
	log "   EVIDENCE read-only attempt: exit=$ro_rc $(printf '%s' "$ro_out" | tr -s ' \n' ' ' | cut -c1-200)"
	if [ "$ro_rc" != 0 ]; then
		fo_check "$sc" "a read-only connection is refused the monitor" 0
	else
		fo_check "$sc" "a read-only connection is refused the monitor" 1 \
			"a read-only libvirt connection was allowed to run qemu-monitor-command on $SOURCE_DOMAIN. vmsync's own fallback is written on the premise that this is refused before any driver dispatch; a host where it succeeds lets a read-only caller taint a domain"
	fi

	# --- 27f. what the taint actually costs --------------------------------
	#
	# The price of the whole route, read from libvirt's own log rather than
	# assumed: the mark is per domain RUN, so it must be there once after the
	# seeding sync asked, and asking again must not add a second. If a future
	# libvirt made it per CALL, the cost of the census would change from one
	# line per guest boot to one per reinit and the owner would want to know.
	#
	# SKIP rather than FAIL when the log cannot be found: this stage's rule is
	# that a check whose evidence is unreadable is not a check that passed.
	local qlog=""
	for cand in "$HOME/.cache/libvirt/qemu/log/$SOURCE_DOMAIN.log" \
		"/var/log/libvirt/qemu/$SOURCE_DOMAIN.log"; do
		if [ -r "$cand" ]; then
			qlog="$cand"
			break
		fi
	done
	if [ -z "$qlog" ] || [ "$SOURCE_LOCAL" != yes ]; then
		ungraded_row "$sc" "libvirt records the monitor taint once per run" SKIP \
			"could not read $SOURCE_DOMAIN's qemu log on this host, so what the taint costs is not in evidence"
		return 0
	fi

	local before after
	before="$(grep -c 'is tainted: custom-monitor' "$qlog" 2>/dev/null || true)"
	virsh_uri "$SOURCE_URI" qemu-monitor-command "$SOURCE_DOMAIN" \
		'{"execute":"query-named-block-nodes"}' >/dev/null 2>&1 || true
	after="$(grep -c 'is tainted: custom-monitor' "$qlog" 2>/dev/null || true)"
	log "   EVIDENCE taint lines in $qlog: before=$before after a second query=$after"

	if [ "${before:-0}" -ge 1 ] && [ "${after:-0}" = "${before:-0}" ]; then
		fo_check "$sc" "libvirt records the monitor taint once per run" 0
	elif [ "${before:-0}" = 0 ]; then
		fo_check "$sc" "libvirt records the monitor taint once per run" 1 \
			"no 'is tainted: custom-monitor' line in $qlog after a sync that asked qemu for its bitmap list. Either this libvirt does not record the taint -- in which case the route is cheaper here than documented -- or the census never ran during the seeding sync, which the route line of stage 23 would also show"
	else
		fo_check "$sc" "libvirt records the monitor taint once per run" 1 \
			"the taint count went from ${before:-0} to ${after:-0} when a second query was issued, so on this host the mark is recorded per CALL rather than per domain run. The cost of asking qemu is then one log line per reinit instead of one per guest boot, and vmsync's own notice -- said once per domain per process -- understates it"
	fi
}

# Stage 24: the commands vmsync runs ON THE TARGET must be supervised --
# bounded where that is safe, and audible always.
#
# WHAT IS BEING TESTED, and why it cannot be a unit test. vmsync drives the
# target by running shell commands over SSH, and every one of them touches the
# replica's storage. If that storage wedges, the command never returns: sshd
# keeps answering keepalives because sshd does not touch the disk, so nothing
# on vmsync's side notices, and the run parks forever holding the target's run
# lock and an open libvirt backup job on the source. Only a process on the
# target can signal such a command, which is what vmsync-bridge-helper's
# supervision does -- own process group, a liveness line a minute carrying the
# child's /proc state, SIGTERM then SIGKILL after a grace, and one verdict
# line back.
#
# The Go tests prove the state machine and, on Linux, the group kill against a
# real child. What they cannot prove is that the two binaries agree over SSH:
# that vmsync builds the invocation the helper expects, that the helper's
# stderr reaches vmsync's log line by line while the command is still running,
# and that a killed command actually fails the run. That is this stage.
#
# Seven sub-tests:
#
#   24a supervise/supervised  -- an ordinary sync's log carries the helper's
#                                verdict for its target commands, which is the
#                                whole path end to end and needs no fault.
#   24b supervise/timeout     -- a command that outlives its -max-runtime is
#                                signalled, and the run FAILS rather than
#                                waiting. The verdict must say so.
#   24c supervise/liveness    -- a command that outruns one reporting interval
#                                produces a liveness line naming its /proc
#                                state, which is the field that turns "the
#                                target is slow" into a diagnosis.
#   24d supervise/unsupervised-- with no usable helper the old unbounded path
#                                is still taken, and the run says so loudly.
#   24e supervise/stall       -- a command making NO progress is signalled;
#                                one still advancing is NOT, however long it
#                                runs. The second half is what proves the
#                                bound discriminates rather than merely
#                                fires.
#   24f supervise/stallwarn   -- a command under -stall-warn, the setting
#                                qemu-img commit runs under, is reported and
#                                never signalled.
#   24g supervise/watchargv   -- a child that setsid()s out of the process
#                                group (qemu-nbd --fork) is still found via
#                                /proc and still killed; without the flag it
#                                survives, which is the control.
#
# Not in the default stage list: 24b deliberately fails a sync, 24c spends a
# reporting interval waiting on purpose, 24e-g spend two each, and all of
# them temporarily point vmsync at a wrapper instead of the real helper.

# SUPERVISE_SHIM_DIR holds the wrapper scripts on the TARGET host, under /tmp
# for CHECKSUM_SHIM_DIR's reason: this must never risk overwriting the
# operator's deployed binary, and vmsync is pointed at the wrapper by flag.
SUPERVISE_SHIM_DIR="/tmp/vmsync-bench-supervise-shim"

# The label of the one target command these probes hijack: the runtime
# directory creation, which is the FIRST supervised command of a run and the
# cheapest. Matched on a fragment of vmsync's own -label text.
#
# One command rather than all of them, and that is not tidiness: every
# supervised command would otherwise inherit the probe's delay, which for 24c
# is a reporting interval each and turns a sync into half an hour.
SUPERVISE_PROBE_LABEL="runtime directory"

# What 24b's probe replaces the hijacked command with: a loop that cannot
# finish and that announces it is alive by touching a file every second.
#
# A STAMP FILE RATHER THAN A PROCESS NAME, and that is not a style choice. The
# obvious check -- pgrep -f 'sleep 300' -- matches the shell that is running
# the pgrep, because that shell's own command line contains the string being
# searched for. It returns a match with nothing running at all, so it can
# neither confirm nor deny a survivor, and a pkill built the same way kills
# the harness's own ssh session. Observing a side effect the probe itself
# produces has no such hazard: the stamp advances only while the loop lives.
#
# THE LOOP IS BACKGROUNDED AND THE SHELL WAITS, which is what gives the check
# its discriminating power. Run in the foreground, the loop is a construct of
# the supervised shell itself, so killing that shell alone stops it -- and the
# stamp then freezes whether the signal reached the process GROUP or only its
# leader, which is precisely the distinction this sub-test exists to make.
# Backgrounded, the loop is a process of its own in the same group: a group
# kill takes it, a leader-only kill leaves it stamping. Verified both ways
# against a deliberately broken helper.
#
# The pid goes in a file too, so cleaning up afterwards needs no matching
# either -- the group is signalled by number.
SUPERVISE_PROBE_STAMP="/tmp/vmsync-bench-supervise-wedge.stamp"
SUPERVISE_PROBE_PIDFILE="/tmp/vmsync-bench-supervise-wedge.pid"
SUPERVISE_PROBE_WEDGE="echo \\$\\$ > $SUPERVISE_PROBE_PIDFILE; sh -c 'while :; do date +%s > $SUPERVISE_PROBE_STAMP; sleep 1; done' & wait"

# How long 24c's probe lingers, which has to OUTLAST the helper's reporting
# interval or there is no liveness line to find. The helper beats once per
# trace.ProgressInterval (one minute); 75s leaves fifteen seconds of slack for
# a loaded target without making the stage much slower. Overridable because
# somebody changing that interval will want to change this with it, and a
# hardcoded 75 would then fail for a reason nothing explains.
BENCH_SUPERVISE_BEAT_WAIT="${BENCH_SUPERVISE_BEAT_WAIT:-75}"

# supervise_install_shim NAME BOUNDFLAGS COMMAND_TEMPLATE -- writes a wrapper
# at $SUPERVISE_SHIM_DIR/NAME and prints its path.
#
# The wrapper passes everything through to the real helper untouched EXCEPT
# the one supervision whose -label matches $SUPERVISE_PROBE_LABEL. For that
# one it drains the command vmsync sent, and runs the real helper again with
# a command of its own and whatever BOUNDFLAGS say.
#
# BOUNDFLAGS is the whole bound, not a number -- "-max-runtime 3s",
# "-stall-after 1s", "-stall-warn 1s -watch-argv /tmp/x.sock". Deliberately
# unquoted where it is used, so it splits into separate arguments; the
# alternative is one flag per parameter and a new parameter every time the
# helper grows a bound.
#
# COMMAND_TEMPLATE is shell text evaluated on the target, where $orig holds
# the command vmsync wanted run -- so a template can replace that command
# ("sleep 300") or extend it ("$orig; sleep 75").
#
# Three things below are deliberate and two of them are the checksum shim's
# lessons, which apply unchanged:
#
# The other MODES exec straight through. The same binary serves the relay,
# the digest pass and the run lock; mangling any of those would break the
# transfer or the lock rather than exercising supervision.
#
# NOT "exec real | ..." for the hijacked case. exec applies to the left
# subshell of a pipeline, not to the shim, so control would return and the
# trailing exec would run the helper a second time against a stdin the first
# invocation had already drained.
#
# The pipeline's status IS the real helper's, because it is the last element.
# That matters here more than for the digest shim: the whole point of 24b is
# that the helper exits 124 and vmsync treats the command as failed, so a
# status swallowed by the shim would make the probe prove nothing.
supervise_install_shim() {
	local name="$1" bounds="$2" template="$3" real
	real="$(bridge_helper_path)"

	run_shell_on "$TARGET_HOST" no "mkdir -p '$SUPERVISE_SHIM_DIR' && cat > '$SUPERVISE_SHIM_DIR/$name' <<'VMSYNC_SUPERVISE_SHIM_EOF'
#!/bin/sh
mine=no
for a in \"\$@\"; do
	case \"\$a\" in
		-checksum|-hold-run-lock|-listen|-connect) exec $real \"\$@\" ;;
		*\"$SUPERVISE_PROBE_LABEL\"*) mine=yes ;;
	esac
done
if [ \"\$mine\" != yes ]; then
	exec $real \"\$@\"
fi
orig=\$(cat)
printf '%s\n' \"$template\" | $real $bounds -kill-grace 2s -label 'bench supervision probe'
exit \$?
VMSYNC_SUPERVISE_SHIM_EOF
chmod +x '$SUPERVISE_SHIM_DIR/$name'" >/dev/null || return 1

	printf '%s\n' "$SUPERVISE_SHIM_DIR/$name"
}

supervise_remove_shims() {
	[ "$DRY_RUN" = yes ] && return 0
	run_shell_on "$TARGET_HOST" no "rm -rf '$SUPERVISE_SHIM_DIR'" >/dev/null 2>&1 || true
	# 24g's daemon too, and on EXIT as well as RETURN. A RETURN trap does
	# not fire for `exit`, and run_vmsync exits the harness outright on an
	# interrupt -- so a Ctrl+C during either of 24g's two-minute waits
	# would otherwise strand a --persistent qemu-nbd that deliberately
	# setsid()'d out of every process group involved, holding its image
	# open with nothing on the host that will ever reap it.
	supervise_nbd_cleanup
}

# supervise_log_has PATTERN -- grep the run just made, quietly.
supervise_log_has() {
	grep -q "$1" "$RUN_LOG" 2>/dev/null
}

stage_supervise() {
	log "=== Stage 24: target commands must be supervised, bounded and audible ==="
	local sc=supervise ok

	if [ "$DRY_RUN" != yes ]; then
		stage_needs_target_shutoff "$CSV" "$sc" "stage supervise" || return 0
		# The helper has to be deployed for there to be anything to test.
		# A SKIP row rather than a FAIL: an estate without the helper is a
		# supported configuration -- 24d is the sub-test that covers it --
		# and reporting its absence as a failure would make this stage
		# unusable on exactly those hosts.
		if ! ssh_host_cmd "$TARGET_HOST" "test -x '$(bridge_helper_path)'" >/dev/null 2>&1; then
			warn "SKIP stage 24: no vmsync-bridge-helper at $(bridge_helper_path) on $TARGET_HOST"
			results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP no helper on the target"
			return 0
		fi
	fi

	# 24a -- the whole path, with nothing tampered with. vmsync logs every
	# line the helper writes to stderr as it arrives, so an ordinary run's
	# log must carry the verdict for its target commands. If this fails the
	# three below prove nothing: they would be testing a wrapper nobody
	# invoked.
	bench_sync "$sc" supervised -reinit
	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" "$sc" supervised-result DRYRUN "" "" "" "" "" "SKIP dry run"
	else
		if bench_sync_ok; then ok=0; else ok=1; fi
		fo_check "$sc" "an ordinary sync succeeds with its target commands supervised" "$ok" "exit=$RUN_RC -- see $RUN_LOG"
		if supervise_log_has 'target: supervise: outcome=completed'; then ok=0; else ok=1; fi
		fo_check "$sc" "the helper's verdict for a target command reaches vmsync's log" "$ok" \
			"no \"target: supervise: outcome=completed\" line in $RUN_LOG -- the commands ran unsupervised, or the verdict never came back"
	fi

	# 24d -- the documented fallback, before anything installs a wrapper:
	# with no usable helper the old unbounded path is taken, and the run has
	# to say so. An operator reading a parked run's log afterwards needs
	# that sentence to know why nothing bounded it.
	#
	# run_vmsync rather than bench_sync, and -no-checksum, because BOTH of
	# the other routes to a missing helper are refusals rather than
	# fallbacks -- which is the point, and is what the first attempt at this
	# sub-test got wrong:
	#
	#   - bench_sync appends BENCH_SYNC_ARGS, which defaults to -compress.
	#     That turns bridging on, and nbdbridge.CheckRemote hard-fails a
	#     bridged run whose helper is missing. The run dies in preflight,
	#     long before the capability line.
	#   - without -no-checksum, the probe that decides the pre-commit check
	#     refuses the run outright for the same missing helper.
	#
	# So the unsupervised path is reachable only by a run that asked for
	# neither bridging nor the integrity check. That is exactly the
	# configuration the fallback exists for, and the only one in which it
	# can be observed.
	run_vmsync "$sc" unsupervised -reinit -no-checksum -bridge-helper-path /nonexistent/vmsync-bridge-helper
	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" "$sc" unsupervised-result DRYRUN "" "" "" "" "" "SKIP dry run"
	else
		if supervise_log_has 'run UNSUPERVISED'; then ok=0; else ok=1; fi
		fo_check "$sc" "a run with no usable helper warns that target commands are unsupervised" "$ok" \
			"no UNSUPERVISED warning in $RUN_LOG"
		# The run itself must still work: an estate with no helper is a
		# supported configuration, and a fallback that cannot complete a
		# sync would not be one.
		if bench_sync_ok; then ok=0; else ok=1; fi
		fo_check "$sc" "a sync with no helper still completes, unsupervised" "$ok" \
			"exit=$RUN_RC -- see $RUN_LOG"
	fi

	[ "$DRY_RUN" = yes ] && return 0

	# Everything below points vmsync at a wrapper on the target, and 24g
	# starts a daemon there; make sure both go away whichever way this
	# stage ends.
	#
	# EXIT as well as RETURN, because a RETURN trap does not fire for
	# `exit` and run_vmsync exits the harness outright on an interrupt --
	# the one path on which 24g's --persistent, setsid()'d qemu-nbd would
	# otherwise be left on the target with nothing to reap it. Cleared
	# before returning, as every other stage here clears its own, so the
	# harness is not left carrying this one's trap into later stages.
	trap 'supervise_remove_shims' RETURN EXIT

	supervise_timeout_subtest
	supervise_liveness_subtest

	# The progress-bound sub-tests, each costing two of the helper's
	# reporting intervals because the bound is counted in beats and the
	# earliest a stall can be declared is the second one. Skippable on
	# their own, for a run that wants the four above without the wait.
	#
	# ORDER MATTERS, for 24c's reason: two of these deliberately fail a
	# sync, and the stage must not END on one. Every sub-test runs with
	# -reinit so a failed run is recovered by the next, but the LAST run of
	# the stage is the state the next stage inherits. 24f succeeds, so it
	# goes last -- stall (fails, then succeeds), watch-argv (fails twice),
	# stall-warn (succeeds).
	if [ "$BENCH_SUPERVISE_STALL" = yes ]; then
		supervise_stall_subtest
		supervise_watch_argv_subtest
		supervise_stall_warn_subtest
		# Belt and braces on the ordering above. Putting the succeeding
		# sub-test last only holds while it actually RUNS: every one of
		# these returns early, before its sync, if its shim cannot be
		# installed -- and the stage would then end on 24g's deliberate
		# failure and hand the next stage a replica left mid-reinit.
		# Costs a sync only on the path where that happened.
		if [ "$RUN_RC" != 0 ]; then
			log "   (the last sub-test left a deliberately failed run; syncing once more so the next stage does not inherit it)"
			bench_sync "$sc" restore -reinit
			if bench_sync_ok; then ok=0; else ok=1; fi
			fo_check "$sc" "the stage leaves a replica the next stage can use" "$ok" \
				"exit=$RUN_RC -- the restoring sync failed too; see $RUN_LOG"
		fi
	else
		log "--- 24e-g: skipped (BENCH_SUPERVISE_STALL=no; they wait several reporting intervals) ---"
		results_row "$CSV" supervise stall "" "" "" "" "" "" "SKIP opted out with BENCH_SUPERVISE_STALL=no"
	fi
	# Cleared here; the RETURN trap just below still does the cleanup.
	trap - EXIT
	return 0
}

# 24b -- a target command that outlives its limit must be killed, and the run
# must FAIL rather than wait.
#
# This is the fault the whole mechanism exists for, and the only way to stage
# it on healthy hardware is to make a command that cannot finish: the probe
# replaces the runtime-directory mkdir with a loop that cannot finish, under a
# three-second limit. Everything after that is the real machinery -- the
# helper's own process group, SIGTERM, the grace, SIGKILL, the verdict, exit
# 124, and vmsync turning that into a failed run.
#
# The run FAILING is the pass condition, not a side effect: before this
# existed, the same situation was a sync that never returned at all.
supervise_timeout_subtest() {
	local sc=supervise shim ok before after survivor
	shim="$(supervise_install_shim timeout "-max-runtime 3s" "$SUPERVISE_PROBE_WEDGE")" || {
		warn "could not install the timeout shim on $TARGET_HOST"
		results_row "$CSV" "$sc" timeout-shim "" "" "" "" "" "" "SKIP shim install failed"
		return 0
	}
	ssh_host_cmd "$TARGET_HOST" "rm -f '$SUPERVISE_PROBE_STAMP' '$SUPERVISE_PROBE_PIDFILE'" >/dev/null 2>&1 || true

	bench_sync "$sc" timeout -reinit -bridge-helper-path "$shim"

	# Non-zero is the pass. A zero here means the command was never bounded
	# and the sync carried on regardless, which is the old behaviour.
	if [ "$RUN_RC" != 0 ]; then ok=0; else ok=1; fi
	fo_check "$sc" "a target command that outlives its limit fails the run" "$ok" \
		"the run exited 0 with a command that could not finish -- nothing bounded it"

	if supervise_log_has 'outcome=timeout'; then ok=0; else ok=1; fi
	fo_check "$sc" "the verdict reports a timeout" "$ok" "no \"outcome=timeout\" in $RUN_LOG"

	# SIGTERM first is not politeness: qemu-nbd removes its own pidfile on
	# TERM, and a SIGKILL leaves it behind for a later teardown to kill -9
	# whatever process has since inherited the number.
	if supervise_log_has 'signalled=TERM'; then ok=0; else ok=1; fi
	fo_check "$sc" "the command was sent SIGTERM before anything harsher" "$ok" \
		"no \"signalled=TERM\" in $RUN_LOG"

	# Did anything survive? The probe stamps a file every second while it
	# lives, so two readings three seconds apart answer it without matching
	# any process: if the stamp moved, the group kill missed something.
	before="$(ssh_host_cmd "$TARGET_HOST" "cat '$SUPERVISE_PROBE_STAMP' 2>/dev/null || echo none" 2>/dev/null | tr -dc '0-9a-z')"
	sleep 3
	after="$(ssh_host_cmd "$TARGET_HOST" "cat '$SUPERVISE_PROBE_STAMP' 2>/dev/null || echo none" 2>/dev/null | tr -dc '0-9a-z')"
	if [ "$before" = "$after" ]; then ok=0; else ok=1; fi
	fo_check "$sc" "the killed command left nothing running on the target" "$ok" \
		"the probe is still stamping $SUPERVISE_PROBE_STAMP on $TARGET_HOST ($before then $after) -- the signal reached the shell alone and not its process group"

	# Clean up by pid, never by pattern: the probe recorded its own, and a
	# pattern match here would hit the harness's own shell.
	survivor="$(ssh_host_cmd "$TARGET_HOST" "cat '$SUPERVISE_PROBE_PIDFILE' 2>/dev/null || true" 2>/dev/null | tr -dc '0-9')"
	if [ -n "$survivor" ]; then
		ssh_host_cmd "$TARGET_HOST" "kill -9 -$survivor 2>/dev/null; kill -9 $survivor 2>/dev/null; rm -f '$SUPERVISE_PROBE_STAMP' '$SUPERVISE_PROBE_PIDFILE'" >/dev/null 2>&1 || true
	fi
}

# 24c -- a command that outruns one reporting interval must be audible while
# it runs, and must say what its child is DOING.
#
# Unbounded on purpose (-max-runtime 0, the setting a qemu-img commit runs
# under), so this proves the half that has no bound to rely on: the liveness
# line. The probe lets the real command finish and then lingers past one
# interval, so the sync still succeeds and what is being tested is only
# whether the wait was visible.
#
# It costs a reporting interval of wall clock, which is why the whole stage is
# opt-in.
supervise_liveness_subtest() {
	local sc=supervise shim ok beat
	beat=$((BENCH_SUPERVISE_BEAT_WAIT))
	shim="$(supervise_install_shim liveness "-max-runtime 0" "\$orig; sleep $beat")" || {
		warn "could not install the liveness shim on $TARGET_HOST"
		results_row "$CSV" "$sc" liveness-shim "" "" "" "" "" "" "SKIP shim install failed"
		return 0
	}

	log "   (this sub-test waits ${beat}s on purpose, for the helper's reporting interval to come round)"
	bench_sync "$sc" liveness -reinit -bridge-helper-path "$shim"

	if bench_sync_ok; then ok=0; else ok=1; fi
	fo_check "$sc" "an unbounded target command is left alone to finish" "$ok" \
		"exit=$RUN_RC -- a command with no runtime limit was not supposed to be signalled; see $RUN_LOG"

	if supervise_log_has 'supervise alive'; then ok=0; else ok=1; fi
	fo_check "$sc" "a command that outruns one interval reports that it is still alive" "$ok" \
		"no \"supervise alive\" line in $RUN_LOG after ${beat}s of waiting"

	# The /proc state is the field that makes the line a diagnosis rather
	# than a pulse: D means uninterruptible I/O, which on a command that only
	# touches the replica's storage means that storage has stopped answering.
	if supervise_log_has 'in state'; then ok=0; else ok=1; fi
	fo_check "$sc" "the liveness line names the child's process state" "$ok" \
		"no \"in state\" in $RUN_LOG -- the line proves this process is alive and nothing about the command"
}

# --- 24e/24f/24g: the PROGRESS bound ----------------------------------------
#
# A clock asks "how long should this take", which cannot be answered for a
# command whose runtime scales with the storage. The progress bound asks "is
# it doing anything", which has the same answer everywhere. The Go tests
# prove the counting against a fake clock and the /proc sampling against real
# processes; what they cannot prove is that vmsync emits the flags, that the
# helper acts on them over SSH, and -- the part resting until now on an
# isolated experiment -- that a daemon which setsid()s out of the helper's
# process group is still found and still killed.
#
# EACH OF THESE COSTS TWO BEATS OF WALL CLOCK, and that is not tunable from
# here. The helper beats once per trace.ProgressInterval and the bound is
# counted in beats, so the earliest a stall can be declared is the second
# beat: one to establish a baseline, one to see nothing has moved. The beat
# interval is deliberately a test-only knob in Go (checksumCfg leaves it
# zero and a unit test enforces that), so the bench pays the real minute.
BENCH_SUPERVISE_STALL="${BENCH_SUPERVISE_STALL:-yes}"

# How long the probes that must OUTLIVE the bound keep going. Must exceed two
# beats or they prove nothing: a command that exits before the second beat was
# never offered the chance to be wrongly killed.
BENCH_SUPERVISE_STALL_WAIT="${BENCH_SUPERVISE_STALL_WAIT:-150}"

# The stall bound the shims hand the helper. Any value under one beat rounds
# up to one beat, so this is "the soonest the mechanism can act" rather than a
# duration anybody waits.
SUPERVISE_STALL_BOUND="1s"

# 24g's throwaway NBD export on the TARGET. A unix SOCKET rather than a port,
# which is not a detail: every port on that host belongs to the bench's own
# allocator or to a real run, and a probe that guessed one could collide with
# a sync running beside it. A socket path collides with nothing and doubles as
# the -watch-argv marker, because it appears verbatim in the daemon's argv and
# in nothing else on the host.
SUPERVISE_NBD_SOCK="/tmp/vmsync-bench-supervise-nbd.sock"
SUPERVISE_NBD_PID="/tmp/vmsync-bench-supervise-nbd.pid"
SUPERVISE_NBD_IMG="/tmp/vmsync-bench-supervise-nbd.qcow2"

# The witness, and 24g is worthless without it.
#
# "the daemon was killed" and "the daemon never started" are the SAME
# observation if the only thing looked at is whether it is running now: no
# qemu-img, an old qemu that rejects the flag combination, a full /tmp, and
# the probe silently has no daemon -- while the stall still fires, because
# the trailing sleep produces it on its own. The verdict would then be green
# with nothing on the host at all, which is the shape this stage has shipped
# twice already.
#
# So the probe records the daemon's pid AND its pgid at the moment it exists,
# and the sub-test refuses to judge the kill until it has read them back. The
# pgid is the better half: it proves the daemon LEFT the process group, which
# is the premise -watch-argv exists for.
SUPERVISE_NBD_WITNESS="/tmp/vmsync-bench-supervise-nbd.witness"

# 24e's own stamp, deliberately not 24b's. Sharing one would couple two
# sub-tests whose probes mean opposite things -- 24b's stamp advancing is a
# FAILURE (something survived a kill), 24e's advancing is the whole point --
# and a leftover from either would be read by the other.
SUPERVISE_ADVANCING_STAMP="/tmp/vmsync-bench-supervise-advancing.stamp"

# supervise_nbd_alive -- "yes" if the probe's qemu-nbd daemon is still there.
#
# By PIDFILE AND ARGV, never by pgrep: pgrep -f would match the shell running
# it (bench.sh learned that one the hard way, see SUPERVISE_PROBE_STAMP), and
# the pidfile alone cannot survive pid reuse across a two-minute window. The
# pid must still exist AND still be the process that owns this socket.
supervise_nbd_alive() {
	# Prints exactly "yes" or "no" on success, and nothing if the host could
	# not be reached -- which the callers must treat as "could not tell",
	# never as an answer. An unreachable target reported as "the daemon is
	# gone" would be a PASS for a probe that never ran.
	ssh_host_cmd "$TARGET_HOST" "p=\$(cat '$SUPERVISE_NBD_PID' 2>/dev/null || true); \
if [ -n \"\$p\" ] && tr '\\0' ' ' < \"/proc/\$p/cmdline\" 2>/dev/null | grep -qF '$SUPERVISE_NBD_SOCK'; then echo yes; else echo no; fi" 2>/dev/null |
		tr -dc 'a-z' || true
}

# supervise_nbd_verdict LABEL WANT DETAIL -- assert the daemon's state,
# standing down rather than guessing when the target could not be asked.
supervise_nbd_verdict() {
	local label="$1" want="$2" detail="$3" alive ok
	alive="$(supervise_nbd_alive)"
	case "$alive" in
	yes | no) ;;
	*)
		warn "could not read the probe daemon's state on $TARGET_HOST, so \"$label\" was not decided"
		results_row "$CSV" supervise "${label// /_}" "" "" "" "" "" "" "SKIP daemon state unreadable"
		return 0
		;;
	esac
	if [ "$alive" = "$want" ]; then ok=0; else ok=1; fi
	fo_check supervise "$label" "$ok" "$detail"
}

supervise_nbd_cleanup() {
	# The SAME pid+argv confirmation supervise_nbd_alive insists on, and for
	# the reason written there: a daemon SIGKILLed by the helper never
	# unlinks its own pidfile, so the number on disk may by now belong to
	# somebody else's process. Killing it by number alone is the pidfile
	# half of the pgrep hazard. The numeric guard matters as much -- a
	# pidfile holding "-1" would otherwise signal every process this user
	# can reach.
	ssh_host_cmd "$TARGET_HOST" "p=\$(cat '$SUPERVISE_NBD_PID' 2>/dev/null || true); \
case \"\$p\" in ''|*[!0-9]*) ;; *) \
if tr '\\0' ' ' < \"/proc/\$p/cmdline\" 2>/dev/null | grep -qF '$SUPERVISE_NBD_SOCK'; then kill -9 \"\$p\" 2>/dev/null || true; fi ;; esac; \
rm -f '$SUPERVISE_NBD_SOCK' '$SUPERVISE_NBD_PID' '$SUPERVISE_NBD_IMG' '$SUPERVISE_NBD_WITNESS'" >/dev/null 2>&1 || true
}

# 24e -- a command making no progress is signalled; one making progress is
# NOT, however long it runs.
#
# TWO RUNS, AND THE SECOND IS THE POINT. A bound that kills everything would
# pass the first assertion perfectly, which is the trap sub-test 4e fell into
# before it grew a control: "it was killed" is satisfied by a mechanism with
# no judgement at all. The advancing probe runs well past the bound and must
# come through untouched, which is the only evidence that the bound
# discriminates rather than merely fires.
supervise_stall_subtest() {
	local sc=supervise shim ok wait

	wait=$((BENCH_SUPERVISE_STALL_WAIT))

	# -- the stalling half: nothing moves, so it must be signalled ---------
	shim="$(supervise_install_shim stall "-stall-after $SUPERVISE_STALL_BOUND" "\$orig; sleep 300")" || {
		warn "could not install the stall shim on $TARGET_HOST"
		results_row "$CSV" "$sc" stall-shim "" "" "" "" "" "" "SKIP shim install failed"
		return 0
	}
	log "   (24e waits for two of the helper's reporting intervals on purpose, for the stall bound to come round)"
	bench_sync "$sc" stall -reinit -bridge-helper-path "$shim"

	if [ "$RUN_RC" != 0 ]; then ok=0; else ok=1; fi
	fo_check "$sc" "a target command making no progress fails the run" "$ok" \
		"the run exited 0 with a command that did nothing for two reporting intervals -- the stall bound never fired"

	# outcome=stalled, not outcome=timeout: the two are different findings
	# and only one of them is evidence about the storage.
	if supervise_log_has 'outcome=stalled'; then ok=0; else ok=1; fi
	fo_check "$sc" "the verdict reports a stall rather than a timeout" "$ok" \
		"no \"outcome=stalled\" in $RUN_LOG -- a wall-clock timeout would say outcome=timeout, and this command had no clock"

	if supervise_log_has 'stalled_beats='; then ok=0; else ok=1; fi
	fo_check "$sc" "the verdict says how many beats showed no progress" "$ok" \
		"no \"stalled_beats=\" in $RUN_LOG -- \"stalled\" without a count invites the question the count answers"

	if supervise_log_has 'NO PROGRESS'; then ok=0; else ok=1; fi
	fo_check "$sc" "the liveness line announced the stall before acting on it" "$ok" \
		"no \"NO PROGRESS\" line in $RUN_LOG -- the first an operator heard of it was the failure"

	# -- the discriminating half: it advances, so it must be left alone ----
	ssh_host_cmd "$TARGET_HOST" "rm -f '$SUPERVISE_ADVANCING_STAMP'" >/dev/null 2>&1 || true
	# NO '$' ANYWHERE IN THE TEMPLATE except the ones bench.sh must expand
	# itself. A template is expanded TWICE -- once by the shim's own printf
	# on the target, then by the shell the helper runs it in -- which is the
	# hazard SUPERVISE_PROBE_WEDGE escapes '\$\$' for. `$(seq 1 N)` written
	# plainly would be evaluated by the shim instead of the command, and a
	# counter variable would expand to nothing at all. `timeout` needs
	# neither, and `|| true` keeps its 124 from failing a run that is
	# supposed to succeed.
	#
	# --foreground IS LOAD-BEARING, not tidiness. GNU timeout calls
	# setpgid(0,0) by default, so it and the worker underneath it leave the
	# supervised process group entirely -- measured on this project's test
	# host: leader pgid 2186736, timeout and its child both 2186738. The
	# group sum would then contain nothing but a shell asleep in wait(),
	# the probe meant to PROVE a working command is spared would read as
	# making no progress, and the bound would kill it. The control would
	# fail for the exact reason it exists to disprove. --foreground
	# suppresses the setpgid; verified the same way.
	shim="$(supervise_install_shim advancing "-stall-after $SUPERVISE_STALL_BOUND" \
		"\$orig; timeout --foreground $wait sh -c 'while :; do date +%s > $SUPERVISE_ADVANCING_STAMP; sleep 1; done' || true")" || {
		warn "could not install the advancing shim on $TARGET_HOST"
		results_row "$CSV" "$sc" advancing-shim "" "" "" "" "" "" "SKIP shim install failed"
		return 0
	}
	log "   (24e now runs a probe that keeps working for ${wait}s under the same bound, which must NOT kill it)"
	bench_sync "$sc" advancing -reinit -bridge-helper-path "$shim"

	# THE PREMISE FIRST, because without it this half is green for a probe
	# that never ran. "the run succeeded" and "nothing stalled" are both
	# trivially true of a command that finished inside the first beat --
	# which is exactly what happens if `timeout` is missing on the target
	# (127, swallowed by the `|| true`), or if the template were malformed.
	# The beat line carries the probe's own label, so matching it proves
	# THIS command outlived a reporting interval rather than some other.
	if supervise_log_has 'supervise alive (bench supervision probe)'; then ok=0; else ok=1; fi
	fo_check "$sc" "the advancing probe outlived a reporting interval" "$ok" \
		"no beat for the probe in $RUN_LOG -- it finished inside the first interval, so it was never offered the chance to be wrongly killed and the two checks below prove nothing"

	if bench_sync_ok; then ok=0; else ok=1; fi
	fo_check "$sc" "a slow target command that is still advancing is never signalled" "$ok" \
		"exit=$RUN_RC -- a command that did work every second for ${wait}s was killed anyway, so the bound is a clock in disguise and every slow-but-healthy command on a loaded array will fail the same way; see $RUN_LOG"

	if supervise_log_has 'outcome=stalled'; then ok=1; else ok=0; fi
	fo_check "$sc" "the advancing command is not reported as stalled" "$ok" \
		"\"outcome=stalled\" in $RUN_LOG for a command that was working throughout"
}

# 24f -- a command that must never be abandoned is still watched.
#
# qemu-img commit runs under -stall-warn: measured exactly like the others,
# signalled never, because a commit interrupted part-way leaves the base image
# in a state no later run can describe. Being unkillable was never a reason
# not to look, and this is the sub-test that says the looking actually
# happens -- delete the watch and every "it was not killed" assertion stays
# green while the one command that can hang for an hour goes silent again.
supervise_stall_warn_subtest() {
	local sc=supervise shim ok wait
	wait=$((BENCH_SUPERVISE_STALL_WAIT))

	shim="$(supervise_install_shim stallwarn "-stall-warn $SUPERVISE_STALL_BOUND" "\$orig; sleep $wait")" || {
		warn "could not install the stall-warn shim on $TARGET_HOST"
		results_row "$CSV" "$sc" stallwarn-shim "" "" "" "" "" "" "SKIP shim install failed"
		return 0
	}
	log "   (24f waits ${wait}s on purpose: a command doing nothing, which must be reported and NOT killed)"
	bench_sync "$sc" stallwarn -reinit -bridge-helper-path "$shim"

	if bench_sync_ok; then ok=0; else ok=1; fi
	fo_check "$sc" "a warn-only command is never signalled however long it does nothing" "$ok" \
		"exit=$RUN_RC -- this is the setting qemu-img commit runs under, and signalling it corrupts the base image; see $RUN_LOG"

	if supervise_log_has 'NO PROGRESS'; then ok=0; else ok=1; fi
	fo_check "$sc" "a warn-only command still reports that it is making no progress" "$ok" \
		"no \"NO PROGRESS\" in $RUN_LOG -- watching in silence is the same as not watching"

	# The line must also say that nothing is about to happen, or an operator
	# reads "NO PROGRESS" and assumes the tool is handling it.
	if supervise_log_has 'NOT signalled'; then ok=0; else ok=1; fi
	fo_check "$sc" "the warning says plainly that the command will not be signalled" "$ok" \
		"no \"NOT signalled\" in $RUN_LOG -- the operator cannot tell whether to intervene"

	# Deliberately NOT asserting 'outcome=completed': every other supervised
	# command in the run emits that line too, so the grep would pass with
	# this probe killed stone dead. "the run succeeded" above already says
	# the only thing a verdict line could add here, and says it about the
	# right command.
	if supervise_log_has 'stalled_beats='; then ok=0; else ok=1; fi
	fo_check "$sc" "the stall reaches the verdict even though nothing was signalled" "$ok" \
		"no \"stalled_beats=\" in $RUN_LOG -- a command that froze and then finished reported a clean completion, which is the state nobody can act on afterwards"
}

# 24g -- a child that daemonises out of the process group is still found.
#
# THE ONE CLAIM HERE THAT NOTHING ELSE TESTS. qemu-nbd --fork calls setsid():
# measured on this project's test host, the daemon's pgid and sid both equal
# its own pid, and it SURVIVED a kill(-pgid) aimed at the group it was started
# in. So the group-wide measurement cannot see it and the group-wide signal
# cannot stop it -- the one process whose health matters would be the one
# process neither watched nor stopped. -watch-argv finds it in /proc by a
# substring of its command line.
#
# TWO RUNS AGAIN, and the second is the control in reverse: the SAME probe
# without -watch-argv must leave the daemon running. If it died anyway the
# flag is proving nothing and something else is doing the killing.
supervise_watch_argv_subtest() {
	local sc=supervise shim ok start witness

	if ! ssh_host_cmd "$TARGET_HOST" "command -v qemu-nbd >/dev/null 2>&1 && command -v qemu-img >/dev/null 2>&1" >/dev/null 2>&1; then
		warn "SKIP 24g: no qemu-nbd/qemu-img on $TARGET_HOST to stage a daemonising child with"
		results_row "$CSV" "$sc" watch-argv "" "" "" "" "" "" "SKIP no qemu-nbd on the target"
		return 0
	fi

	# The probe: create a tiny image, start a REAL qemu-nbd --fork on it so a
	# real setsid() happens, then do nothing so the group stalls. The daemon
	# is idle too, so it makes no progress either and the bound fires on the
	# pair of them -- which is the situation being tested.
	# The witness is written with `cat FILE > FILE` and `ps -o pgid=`, never
	# with a command substitution: a $(...) in a template is evaluated by
	# the SHIM, one layer too early, when the daemon does not exist yet.
	start="\$orig; rm -f '$SUPERVISE_NBD_SOCK' '$SUPERVISE_NBD_PID' '$SUPERVISE_NBD_WITNESS'; \
qemu-img create -f qcow2 '$SUPERVISE_NBD_IMG' 1M >/dev/null 2>&1; \
qemu-nbd --fork --persistent --read-only --format=qcow2 --socket='$SUPERVISE_NBD_SOCK' --pid-file='$SUPERVISE_NBD_PID' '$SUPERVISE_NBD_IMG'; \
cat '$SUPERVISE_NBD_PID' > '$SUPERVISE_NBD_WITNESS' 2>/dev/null; \
ps -o pid=,pgid=,sid= -C qemu-nbd >> '$SUPERVISE_NBD_WITNESS' 2>/dev/null; \
sleep 300"

	# -- with the flag: the daemon must die with the group ----------------
	supervise_nbd_cleanup
	shim="$(supervise_install_shim watchargv \
		"-stall-after $SUPERVISE_STALL_BOUND -watch-argv $SUPERVISE_NBD_SOCK" "$start")" || {
		warn "could not install the watch-argv shim on $TARGET_HOST"
		results_row "$CSV" "$sc" watchargv-shim "" "" "" "" "" "" "SKIP shim install failed"
		return 0
	}
	log "   (24g starts a real qemu-nbd --fork on $TARGET_HOST and waits two reporting intervals for the bound)"
	bench_sync "$sc" watchargv -reinit -bridge-helper-path "$shim"

	# TWO premises, and neither is optional.
	#
	# That the bound fired at all -- otherwise nothing was killed and the
	# daemon's survival says nothing about -watch-argv.
	if supervise_log_has 'outcome=stalled'; then ok=0; else ok=1; fi
	fo_check "$sc" "the watch-argv probe reached its stall bound" "$ok" \
		"no \"outcome=stalled\" in $RUN_LOG -- the probe never stalled, so whether the daemon died says nothing"

	# And that there WAS a daemon. Without this, "qemu-nbd is gone" is also
	# what a host with no qemu-nbd at all looks like, and the sub-test
	# passes having tested nothing. The witness is written by the probe at
	# the moment the daemon exists.
	witness="$(ssh_host_cmd "$TARGET_HOST" "cat '$SUPERVISE_NBD_WITNESS' 2>/dev/null || true" 2>/dev/null | tr -s ' \n' ' ' || true)"
	if [ -n "$(printf '%s' "$witness" | tr -dc '0-9')" ]; then ok=0; else ok=1; fi
	fo_check "$sc" "the watch-argv probe really did start a daemon to kill" "$ok" \
		"nothing in $SUPERVISE_NBD_WITNESS on $TARGET_HOST -- qemu-nbd never came up, so \"it is gone now\" is not evidence of anything"
	log "   EVIDENCE: the probe's daemon, as pid/pgid/sid while it lived: ${witness:-<none>}"

	supervise_nbd_verdict "a daemon that left the process group is still killed" no \
		"qemu-nbd is still serving $SUPERVISE_NBD_SOCK on $TARGET_HOST after the helper gave up. It called setsid(), so the group kill could not reach it and -watch-argv was supposed to"
	supervise_nbd_cleanup

	# -- without the flag: the daemon must SURVIVE ------------------------
	#
	# Not belt and braces. If it dies here too, something other than
	# -watch-argv is killing it and the assertion above is measuring that
	# something instead -- the probe would be green whether the flag worked
	# or not, which is the failure mode this whole stage keeps running into.
	shim="$(supervise_install_shim nowatchargv "-stall-after $SUPERVISE_STALL_BOUND" "$start")" || {
		warn "could not install the no-watch-argv control shim on $TARGET_HOST"
		results_row "$CSV" "$sc" nowatchargv-shim "" "" "" "" "" "" "SKIP shim install failed"
		return 0
	}
	log "   (24g now runs the same probe WITHOUT -watch-argv, where the daemon is expected to survive)"
	bench_sync "$sc" nowatchargv -reinit -bridge-helper-path "$shim"

	# The control needs its own premise for the same reason: a control run
	# where nothing was ever signalled leaves the daemon up trivially, and
	# would stay green even if the group kill had started reaching strays.
	if supervise_log_has 'outcome=stalled'; then ok=0; else ok=1; fi
	fo_check "$sc" "the control run also reached its stall bound" "$ok" \
		"no \"outcome=stalled\" in $RUN_LOG for the control -- nothing was killed, so the daemon surviving proves nothing"

	supervise_nbd_verdict "without -watch-argv the escaped daemon is left running, as the control" yes \
		"qemu-nbd is gone from $TARGET_HOST even though nothing was watching its argv -- so the previous check was not measuring -watch-argv, and something else is reaping it"
	supervise_nbd_cleanup
}

# --- Stage 25: the exclude metadata field -----------------------------------
#
# WHAT IS BEING TESTED. `exclude` is the one field in vmsync's metadata
# namespace an operator writes and vmsync only ever reads: exclude=report-only
# leaves a domain inventoried and reported but never synced, scheduled, fenced
# or operated on, and exclude=fully-ignored additionally removes it from the
# agent's view entirely. The Go tests cover the decision (libvirtsync.Excluded),
# the assessment (inventory.Assess) and the gates themselves.
#
# WHAT THEY CANNOT COVER is the part that was broken when this shipped: whether
# the field an OPERATOR writes is the field vmsync reads. The engine writes its
# own metadata children unprefixed; `virsh metadata --set` writes them
# prefixed, because virsh applies the --key prefix itself. The first version of
# the documentation told operators to pass a payload that virsh stored as
# <vmsync:vmsync:vmsync> -- double-prefixed, accepted with "Metadata modified",
# and read by nothing. Every unit test passed throughout, because every unit
# test built the XML the way vmsync writes it. Only a real virsh against a real
# libvirt catches that, which is this stage.
#
# Seven sub-tests, all engine-side -- no agent needed:
#
#   25a baseline     -- the pair syncs before anything is excluded, so a later
#                       refusal means the exclusion and not a broken fixture.
#   25b set          -- the DOCUMENTED virsh command stores metadata vmsync can
#                       read back, and the element is not double-prefixed.
#   25c refused      -- a sync is refused, names the field, and leaves the
#                       replica's last_checkpoint untouched.
#   25d no-failure   -- the refusal does NOT count toward failure_count: an
#                       administrative decision is not a broken sync, and
#                       counting it would make an excluded replica slowly
#                       unpromotable.
#   25e explain      -- -explain-domain still RUNS on an excluded domain and
#                       says why. It is exempt from the gate precisely so an
#                       operator can discover the exclusion; exempt and silent
#                       would buy nothing.
#   25f typo         -- an unrecognised value still refuses. Fail-closed: a
#                       misspelling that resumed replication would do the one
#                       thing the operator was preventing.
#   25g lifted       -- removing the field makes the pair sync again. The
#                       property that makes the whole feature safe to use.
#
# Not in the default stage list, for one reason: it writes metadata to the
# bench SOURCE domain. That is the one thing here that could outlive a crashed
# run and then silently stop every later stage -- and every later RUN --
# syncing, with the cause buried in metadata nobody thinks to read.
#
# Three things make that safe enough to ship. The teardown is on EXIT as well
# as RETURN, so an interrupt does not strand it. It restores the element
# VERBATIM rather than removing it, so a source carrying replica_targets keeps
# them -- `virsh metadata --set` replaces the whole element, and dropping
# replica_targets would unpair the VM permanently. And 25g re-reads the field
# afterwards to prove it is gone rather than trusting the write.

# The element as it stood before this stage touched it, restored verbatim on
# the way out. Empty when the stage never got as far as writing.
EXCLUDE_SAVED_META=""
EXCLUDE_TOUCHED=no

# exclude_restore -- put the source's metadata back exactly as it was.
#
# ON EXIT, not only on RETURN, and that is the whole safety argument for this
# stage. A RETURN trap does not fire for `exit`, and run_vmsync exits the
# harness outright on an interrupt -- so a Ctrl+C in the middle of 25c would
# otherwise leave exclude=report-only on the bench source, where it would
# refuse every sync in every later stage and in every later RUN, with the
# reason buried in metadata nobody thinks to read.
exclude_restore() {
	[ "$DRY_RUN" = yes ] && return 0
	[ "$EXCLUDE_TOUCHED" = yes ] || return 0
	if [ -n "$EXCLUDE_SAVED_META" ]; then
		vmsync_meta_restore "$SOURCE_URI" "$SOURCE_DOMAIN" "$EXCLUDE_SAVED_META"
	else
		# There was no vmsync element before, so the exclusion is the whole
		# of it and removing the element restores the original state.
		virsh_uri "$SOURCE_URI" metadata "$SOURCE_DOMAIN" --uri "$VMSYNC_METADATA_URI" \
			--key vmsync --remove --config >/dev/null 2>&1 || true
	fi
	EXCLUDE_TOUCHED=no
	# Said out loud, every time: an operator reading this log after an
	# interrupted run needs to know the source was left clean.
	log "   (the source's vmsync metadata has been restored)"
}

# exclude_set VALUE -- write exclude=VALUE on the source, preserving every
# other field, and report whether vmsync can read it back.
exclude_set() {
	local value="$1" saved
	saved="$(vmsync_meta_set_field "$SOURCE_URI" "$SOURCE_DOMAIN" exclude "$value")" || return 1
	EXCLUDE_TOUCHED=yes
	# Only the FIRST save is kept: 25f overwrites the value, and saving
	# again would record the excluded state as the thing to restore.
	if [ -z "$EXCLUDE_SAVED_META" ]; then
		EXCLUDE_SAVED_META="$saved"
	fi
	return 0
}

stage_exclude() {
	log "=== Stage 25: the exclude metadata field ==="
	local sc=exclude ok before after fc_before fc_after stored readback out

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" "$sc" dryrun DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi

	stage_needs_target_shutoff "$CSV" "$sc" "stage exclude" || return 0

	# vmsync_meta_set_field declines on a domain whose metadata it cannot
	# recognise, and a source that has never synced has no vmsync element at
	# all. Both are SKIPs rather than failures: this stage tests the field,
	# not whether the fixture has been synced yet.
	if ! virsh_uri "$SOURCE_URI" metadata "$SOURCE_DOMAIN" --uri "$VMSYNC_METADATA_URI" --config >/dev/null 2>&1; then
		warn "SKIP stage 25: $SOURCE_DOMAIN carries no vmsync metadata to splice into -- run one sync first"
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP no vmsync metadata on the source"
		return 0
	fi

	trap 'exclude_restore' RETURN EXIT

	# --- 25a: the control ---------------------------------------------------
	#
	# Before anything is excluded, so a refusal below is the exclusion and
	# not a pair that was already broken. Every later sub-test rests on this.
	bench_sync "$sc" baseline -reinit
	if bench_sync_ok; then ok=0; else ok=1; fi
	fo_check "$sc" "the pair syncs before anything is excluded" "$ok" \
		"exit=$RUN_RC -- the fixture is broken, so nothing below would mean anything; see $RUN_LOG"
	if [ "$ok" != 0 ]; then
		trap - EXIT
		return 0
	fi
	before="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
	fc_before="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" failure_count)"
	[ -n "$fc_before" ] || fc_before=0

	# --- 25b: the operator's own command ------------------------------------
	#
	# THE SUB-TEST THIS STAGE EXISTS FOR. vmsync writes its metadata children
	# unprefixed; virsh writes them prefixed. Reading back through vmsync's
	# own parser is the only way to know the two agree.
	if ! exclude_set report-only; then
		warn "SKIP stage 25: could not write the exclude field to $SOURCE_DOMAIN"
		results_row "$CSV" "$sc" set "" "" "" "" "" "" "SKIP metadata not writable"
		trap - EXIT
		return 0
	fi
	readback="$(vmsync_meta_field "$SOURCE_URI" "$SOURCE_DOMAIN" exclude)"
	if [ "$readback" = report-only ]; then ok=0; else ok=1; fi
	fo_check "$sc" "vmsync reads back the exclude field virsh wrote" "$ok" \
		"wrote exclude=report-only with virsh and vmsync's own reader returned '${readback}' -- the field an operator sets is not the field vmsync reads"

	# The double-prefix trap, checked directly rather than inferred: virsh
	# accepts a prefixed payload, prints "Metadata modified", and stores
	# <vmsync:vmsync:vmsync>, which nothing reads. The read above would
	# already have failed, but this names the cause instead of leaving
	# somebody to find it.
	stored="$(virsh_uri "$SOURCE_URI" dumpxml --inactive "$SOURCE_DOMAIN" 2>/dev/null | tr -d ' \t')"
	case "$stored" in
	*"<vmsync:vmsync:vmsync"*) ok=1 ;;
	*) ok=0 ;;
	esac
	fo_check "$sc" "the metadata element is not double-prefixed" "$ok" \
		"$SOURCE_DOMAIN's metadata contains <vmsync:vmsync:vmsync>, which virsh accepts and no reader recognises"

	# --- 25c: the refusal ---------------------------------------------------
	bench_sync "$sc" refused
	if [ "$RUN_RC" != 0 ]; then ok=0; else ok=1; fi
	fo_check "$sc" "a sync is refused while the source is excluded" "$ok" \
		"the run exited 0 with exclude=report-only on $SOURCE_DOMAIN -- the exclusion did nothing"

	if grep -q 'exclude' "$RUN_LOG" 2>/dev/null; then ok=0; else ok=1; fi
	fo_check "$sc" "the refusal names the field" "$ok" \
		"no mention of 'exclude' in $RUN_LOG -- an operator reading this later cannot tell why the sync stopped"

	# The replica must be untouched, not merely unsynced: a refusal that got
	# far enough to move the checkpoint would leave the next incremental
	# working from a baseline no copy corresponds to.
	after="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
	if [ "$before" = "$after" ]; then ok=0; else ok=1; fi
	fo_check "$sc" "the refused sync left the replica untouched" "$ok" \
		"last_checkpoint moved from '$before' to '$after' during a refused run"

	# --- 25d: not counted as a failure --------------------------------------
	#
	# An administrative decision is not a broken sync. Counting it would make
	# a deliberately excluded replica slowly unpromotable, since a non-zero
	# failure_count blocks promotion -- the same reasoning the role gate's
	# own exemption rests on.
	fc_after="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" failure_count)"
	[ -n "$fc_after" ] || fc_after=0
	if [ "$fc_before" = "$fc_after" ]; then ok=0; else ok=1; fi
	fo_check "$sc" "the refusal is not counted as a sync failure" "$ok" \
		"failure_count went from '$fc_before' to '$fc_after' -- an excluded replica would slowly become unpromotable"

	# --- 25e: the verb that explains ----------------------------------------
	#
	# -explain-domain is exempt from the exclusion gate so that an operator
	# can find out WHY a VM is idle. Exempt and silent about the exclusion
	# would buy nothing, which is what it did until this was noticed.
	# requireLocalURI: the verb reads the domain's own journal beside its
	# disks, so it refuses a remote -target-uri. Only runnable here when the
	# harness is on the source host, which is the ordinary configuration.
	if [ "$SOURCE_LOCAL" != yes ]; then
		results_row "$CSV" "$sc" explain "" "" "" "" "" "" "SKIP -explain-domain needs a local source"
	else
		out="$("$VMSYNC_BIN" -explain-domain "$SOURCE_DOMAIN" -target-uri "$SOURCE_URI" 2>&1)" || true
		case "$out" in
		*exclude*) ok=0 ;;
		*) ok=1 ;;
		esac
		fo_check "$sc" "-explain-domain runs on an excluded domain and says so" "$ok" \
			"-explain-domain produced no mention of the exclusion: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)"
	fi

	# --- 25f: a typo still excludes -----------------------------------------
	if exclude_set ful; then
		bench_sync "$sc" typo
		if [ "$RUN_RC" != 0 ]; then ok=0; else ok=1; fi
		fo_check "$sc" "an unrecognised exclude value still refuses" "$ok" \
			"the run exited 0 with exclude=ful -- a misspelling resumed replication, which is the one thing the operator was preventing"
	else
		results_row "$CSV" "$sc" typo "" "" "" "" "" "" "SKIP could not write the typo value"
	fi

	# --- 25g: lifting it ----------------------------------------------------
	#
	# The property that makes the feature safe to use at all. Done through
	# the same restore path the teardown uses, so this also proves the
	# teardown works -- a stage that left the source excluded would be worse
	# than no stage.
	exclude_restore
	readback="$(vmsync_meta_field "$SOURCE_URI" "$SOURCE_DOMAIN" exclude)"
	if [ -z "$readback" ]; then ok=0; else ok=1; fi
	fo_check "$sc" "removing the field clears the exclusion" "$ok" \
		"the source still reads exclude='${readback}' after the restore -- every later stage would be refused"

	bench_sync "$sc" lifted
	if bench_sync_ok; then ok=0; else ok=1; fi
	fo_check "$sc" "the pair syncs again once the exclusion is lifted" "$ok" \
		"exit=$RUN_RC -- the exclusion is not reversible, which makes it unusable; see $RUN_LOG"

	# Cleared because exclude_restore above already ran and the RETURN trap
	# will run it again harmlessly; what must not persist is the EXIT trap,
	# which other stages would then inherit.
	trap - EXIT
	return 0
}

# ignore_disk_restore -- detach the raw disk this stage planted.
#
# From a RETURN and EXIT trap, like stage_exclude's own restore, because the
# consequence of not restoring is not local: the planted disk is RAW, so
# source_qcow_devs cannot see it and stage 15's disk count, the base
# fingerprints and the target paths all still look right -- while every sync in
# every later stage is refused and the report names nothing.
# ignore_disk_plantable -> 0 to go ahead, 2 when the source is not running at
# all, 1 when it is running but a disk attached to it could not be taken off
# again. Sets IGNORE_DISK_PLANT_STATE to the state it read.
#
# TWO SEPARATE REASONS TO STAND DOWN, because the remedies have nothing to do
# with each other and one message covering both would send the reader the wrong
# way.
#
# rc 2 -- not running. Every sync in this stage needs a running source: vmsync
# refuses an inactive one outright ("require running state before sync"), so
# the refusals the stage asserts would be THAT refusal rather than the
# unreplicable-disk one it is testing. Measured, not assumed: against a shut
# off source the stage reported six failures, every one of them the fixture
# being down.
#
# rc 1 -- running, but nothing in there can release the disk. Detaching a
# --persistent attach from a running domain needs the guest to acknowledge a
# PCI hot-unplug, and a fixture with no OS never will. The leftover then sits
# in the LIVE definition, where it refuses every sync for the rest of the run
# and the next one too, because the live document belongs to the running qemu
# and only a stop clears it. Two ways past it:
#   - an org.qemu.guest_agent channel, so there is a guest in there that can
#     answer the unplug. Structural, and the same question
#     wait_for_guest_agent asks -- rc 2 there, an unreadable definition, is not
#     a yes, so it falls through to the knob rather than assuming a guest;
#   - PROBE_MAY_STOP_SOURCE=yes, which lets ignore_disk_clear_live_leftover
#     stop the domain during the teardown and clear the leftover that way.
#
# BARE, not captured, like target_persistence: the caller needs the answer and
# the state it rests on, and a captured call would lose the assignment to its
# subshell.
ignore_disk_plantable() {
	IGNORE_DISK_PLANT_STATE="$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)"
	[ "$IGNORE_DISK_PLANT_STATE" = running ] || return 2
	domain_agent_channel "$SOURCE_URI" "$SOURCE_DOMAIN" && return 0
	[ "${PROBE_MAY_STOP_SOURCE:-no}" = yes ] && return 0
	return 1
}

# ignore_disk_clear_live_leftover -> 0 once the planted disk is gone from the
# source's LIVE definition, non-zero when it is still there or when clearing it
# was not permitted.
#
# THE THIRD WAY OUT of stage 28's plant gate, and the only one that works on a
# fixture with no guest. A hot-unplug the guest never acknowledges takes the
# disk out of the PERSISTENT definition and leaves it in the live one, and
# nothing but a stop clears that: the live document belongs to the running
# qemu, which will not drop a device the guest never released.
#
# Only for a live-ONLY leftover: a disk still in the persistent definition
# comes back with the domain, so stopping it would cost an outage and fix
# nothing. And only on PROBE_MAY_STOP_SOURCE=yes, the same knob the probe
# stages use for the same intervention -- stopping somebody's source is theirs
# to authorise, not this stage's to decide.
#
# graceful first and destroy second, announced rather than silent. The fixture
# that reaches here is by construction one with no guest to answer ACPI: a
# guest that could answer would have acknowledged the unplug and left nothing
# to clear. Both are stops the knob authorises, and the alternative is leaving
# the rig refusing every sync until somebody restarts the domain by hand.
ignore_disk_clear_live_leftover() {
	[ "${PROBE_MAY_STOP_SOURCE:-no}" = yes ] || return 1
	if virsh_uri "$SOURCE_URI" dumpxml --inactive "$SOURCE_DOMAIN" 2>/dev/null | grep_q "dev='$IGNORE_DISK_PLANTED'"; then
		return 1
	fi
	log "   PROBE_MAY_STOP_SOURCE=yes: stopping $SOURCE_DOMAIN to clear the live-only $IGNORE_DISK_PLANTED its guest never released"
	graceful_shutdown "$SOURCE_URI" "$SOURCE_DOMAIN" "$SOURCE_SHUTDOWN_WAIT_SECONDS" "source $SOURCE_DOMAIN" || true
	local state
	state="$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)"
	if [ "$state" != shutoff ]; then
		log "     no ACPI answer in ${SHUTDOWN_WAITED:-?}s, so destroying it -- this fixture has no guest to ask"
		virsh_uri "$SOURCE_URI" destroy "$SOURCE_DOMAIN" >/dev/null 2>&1 || true
	fi
	# Owns getting it back, like settle_stopped: a source left shut off fails
	# every later stage for a reason that has nothing to do with what they test.
	virsh_uri "$SOURCE_URI" start "$SOURCE_DOMAIN" >/dev/null 2>&1 || true
	state="$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)"
	if [ "$state" != running ]; then
		warn "could not restart $SOURCE_DOMAIN after clearing $IGNORE_DISK_PLANTED (state=$state) -- start it by hand ('virsh -c $SOURCE_URI start $SOURCE_DOMAIN')"
	fi
	if source_dev_attached "$IGNORE_DISK_PLANTED"; then
		return 1
	fi
	return 0
}

ignore_disk_restore() {
	[ -n "${IGNORE_DISK_PLANTED:-}" ] || return 0
	virsh_uri "$SOURCE_URI" detach-disk "$SOURCE_DOMAIN" "$IGNORE_DISK_PLANTED" --persistent >/dev/null 2>&1
	# The stop is the second attempt, not the first: a guest that acknowledges
	# the unplug needs no outage, and this only runs when the detach above left
	# something behind. It declines on its own when it is not permitted or when
	# the leftover is one a restart would not clear.
	if source_dev_attached "$IGNORE_DISK_PLANTED"; then
		ignore_disk_clear_live_leftover || true
	fi
	# Verified, not assumed. A detach that silently failed leaves the fixture
	# unsyncable for every stage after this one.
	if source_dev_attached "$IGNORE_DISK_PLANTED"; then
		# The remedy depends on WHICH document still carries it, and getting
		# that wrong wastes the reader's time: a detach the guest never
		# acknowledged removes the config entry and leaves the live one, so
		# `--persistent` then fails with "no disk found whose source or target
		# is that dev" against a domain that visibly still has it.
		local still_persistent="--live"
		if virsh_uri "$SOURCE_URI" dumpxml --inactive "$SOURCE_DOMAIN" 2>/dev/null | grep_q "dev='$IGNORE_DISK_PLANTED'"; then
			still_persistent="--persistent"
		fi
		warn "stage 28 could NOT detach the disk it planted: $SOURCE_DOMAIN still carries $IGNORE_DISK_PLANTED in its $([ "$still_persistent" = --live ] && printf 'LIVE definition only' || printf 'definition'), so EVERY later sync in this run will be REFUSED for it -- vmsync reads the live XML. The usual cause is a guest that did not acknowledge the PCI hot-unplug, which needs a running OS with virtio drivers; a fixture with no guest never will. Remove it with 'virsh -c $SOURCE_URI detach-disk $SOURCE_DOMAIN $IGNORE_DISK_PLANTED $still_persistent' (or restart the domain, which clears a live-only leftover) and delete ${IGNORE_DISK_FILE:-the planted file} on $SOURCE_HOST."
		results_row "$CSV" ignore-disk cleanup "" "" "" "" "" "" "FAIL the planted disk is still attached"
	else
		run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "rm -f '${IGNORE_DISK_FILE}'" >/dev/null 2>&1 || true
		IGNORE_DISK_PLANTED=""
	fi
}

# source_nonqcow_devs -> the target devs of the source's disks vmsync will not
# replicate: anything that is not a cdrom and not qcow2.
#
# The sibling of source_qcow_devs, and the reason this stage can assert which
# dev it planted and which dev the refusal must name rather than trusting its
# own bookkeeping.
source_nonqcow_devs() {
	# `|| true` on the XPath stage ALONE, and the scoping is the point.
	#
	# An empty nodeset is the ORDINARY answer here: most fixtures have no
	# non-qcow2 disk at all. xmllint reports that by exiting 11, which under
	# `set -o pipefail` fails the whole pipeline -- and at any call site not
	# already inside an `if`, that ends the run. source_qcow_devs has the same
	# shape and never meets it, because a fixture always has a qcow2 disk.
	#
	# Scoped to the one component rather than the pipeline, so a virsh that
	# cannot answer still fails: "this domain could not be read" and "this
	# domain has no such disk" must not arrive as the same empty string.
	# THE LIVE DOCUMENT, not --inactive, and the difference is the whole point.
	# vmsync refuses from GetXMLDesc(0) -- the live definition -- so that is
	# the only document that decides whether a sync is refused. A disk can sit
	# in one and not the other: `virsh attach-disk --config` puts it only in
	# the persistent one, and a hot-UNPLUG the guest never acknowledges leaves
	# it only in the live one.
	#
	# This function is both the stage's precondition and its cleanup check, so
	# reading the persistent document would let the restore report a clean
	# fixture while the live domain still carried the disk -- wedging every
	# later sync in the run with nothing naming the cause.
	virsh_uri "$SOURCE_URI" dumpxml "$SOURCE_DOMAIN" 2>/dev/null |
		{ xmllint --xpath "//disk[not(@device='cdrom')][not(driver/@type='qcow2')]/target/@dev" - 2>/dev/null || true; } |
		tr ' ' '\n' | sed -n 's/.*dev="\([^"]*\)".*/\1/p'
}

# source_dev_attached DEV -> 0 when the source domain still carries a disk at
# that target dev, whatever its format.
#
# What ignore_disk_restore and ignore_disk_clear_live_leftover ask, and the
# reason they do not ask source_nonqcow_devs: stage 28 plants TWO disks over
# its life, a raw one and a qcow2 one, and source_nonqcow_devs excludes qcow2
# by construction. Asked of it, a qcow2 plant reads as detached the moment it
# is attached -- so the restore would report a clean fixture, delete the
# backing file of a disk the live domain still had open, and leave every later
# stage's sync refused with nothing naming the cause.
#
# The question a restore has is "is this dev still there", which is about the
# dev and not about the format, so this is the narrower question as well as
# the correct one. domblklist reads the ACTIVE definition of a running domain,
# which is the document vmsync refuses from and therefore the only one that
# decides whether the fixture is usable again.
source_dev_attached() {
	domain_disk_devs "$SOURCE_URI" "$SOURCE_DOMAIN" | grep_q -x "$1"
}

# source_pcie_ports_full -> 0 when every pcie-root-port on the source already
# has a device, 1 when at least one is free or the domain has none at all, 2
# when the definition could not be read.
#
# Why it is asked: the plant is a virtio disk, which on q35 is a PCIe device,
# and libvirt will only place one in a free pcie-root-port -- never on a legacy
# PCI bus, so an empty pcie-to-pci-bridge is no help. Root ports come from the
# definition and cannot be hot-added, which makes a full set a property of the
# FIXTURE that no run can fix, and the one thing the operator has to be told.
#
# Read from the XML and not from libvirt's refusal, for the reason
# domain_agent_channel gives: the daemon formats its own messages in its own
# locale, so "No more available PCI slots" arrives in whatever language
# libvirtd was started in -- and a daemon with an idle timeout is restarted by
# whichever client next wakes it, so that language is not even stable per host.
#
# A pci controller's index IS the bus it provides, which is why this compares
# rather than counts: one of those indices may be a pcie-to-pci-bridge, and a
# device on ITS bus would make a count read one port too full.
source_pcie_ports_full() {
	local xml buses port seen=no
	xml="$(virsh_uri "$SOURCE_URI" dumpxml "$SOURCE_DOMAIN" 2>/dev/null)" || return 2
	[ -n "$xml" ] || return 2
	# Space-padded on both sides so a case match cannot see 0x01 inside 0x010.
	buses=" $(printf '%s' "$xml" |
		{ xmllint --xpath "//address[@type='pci']/@bus" - 2>/dev/null || true; } |
		tr ' ' '\n' | sed -n 's/.*bus="\([^"]*\)".*/\1/p' | tr '\n' ' ')"
	for port in $(printf '%s' "$xml" |
		{ xmllint --xpath "//controller[@type='pci'][@model='pcie-root-port']/@index" - 2>/dev/null || true; } |
		tr ' ' '\n' | sed -n 's/.*index="\([^"]*\)".*/\1/p'); do
		seen=yes
		case "$buses" in
		*" $(printf '0x%02x' "$port") "*) ;;
		*) return 1 ;;
		esac
	done
	# No root ports at all is not a full set: on i440fx a virtio disk goes on
	# the legacy bus, so claiming the ports are full would name a fix that has
	# nothing to do with that fixture's refusal.
	[ "$seen" = yes ] || return 1
	return 0
}

# source_disk_path DEV -> that disk's <source file> on the source domain.
#
# THE LIVE DOCUMENT, like source_qcow_devs and source_nonqcow_devs above, and
# for a plainer reason than theirs: every dev that reaches this comes out of
# one of those two, so reading the path from the persistent definition would
# answer a question about a different document than the one the dev was read
# from. A disk can sit in one and not the other -- `attach-disk --config` puts
# it only in the persistent one, a hot-unplug the guest never acknowledges
# leaves it only in the live one -- and where the two disagree about a path,
# the live one is the one that says where qemu actually has a file open. That
# is what this answer is used for: picking a directory on the host that this
# libvirt and its qemu can already write in.
source_disk_path() {
	virsh_uri "$SOURCE_URI" dumpxml "$SOURCE_DOMAIN" 2>/dev/null |
		xmllint --xpath "string(//disk[target/@dev='$1']/source/@file)" - 2>/dev/null
}

# target_file_exists GLOB -> true when the replica's disk directory on the
# target has a file matching it.
#
# A glob rather than a literal so the aside's unix stamp does not have to be
# guessed, and run on the TARGET because that is where the file is.
target_file_exists() {
	run_shell_on "$TARGET_HOST" no "ls -d ${TARGET_DISK_PATH}/$1 >/dev/null 2>&1 && echo YES || echo NO" 2>/dev/null |
		grep_q -x YES
}

# target_aside_count BASE -> how many displaced sets of that disk there are.
target_aside_count() {
	run_shell_on "$TARGET_HOST" no "ls -d ${TARGET_DISK_PATH}/$1.vmsync-replaced-* 2>/dev/null | wc -l" 2>/dev/null | tr -d '[:space:]'
}

# ignore_disk_renamed_phase SCENARIO DEV FILE -- inside 28g: the source's disk
# file is renamed under its replica.
#
# `virsh blockpull` flattens an external snapshot upwards: the overlay becomes
# the disk's only file, and the file the replica was named after goes out of
# use. libvirt carries the checkpoint's bitmap across the pull, so nothing but
# the name stands between the pair and an incremental sync. vmsync has to keep
# the replica under the file its own definition names (keepReplicaNames in
# cmd/vmsync), or every sync is refused for a "missing" replica until a full
# copy is made.
#
# ON THE DISK 28g PLANTED, for the reason that phase gives: pulling a fixture's
# own disk would copy all of its data into a new file and leave the VM on it.
#
# IT PUTS THE NAME BACK before returning, with a blockcopy onto the original
# file name. The exclusion checks that follow look for the replica by the name
# of the source's file, and an excluded disk has no definition entry to keep a
# name in.
#
# Returns non-zero when the name could not be put back, so the caller stands its
# remaining checks down rather than asking them about a file the disk is not on.
ignore_disk_renamed_phase() {
	local sc="$1" qdev="$2" qfile="$3"
	local ok out other
	local pulled="${qfile%.qcow2}.pulled"
	local label="a sync stays incremental after the source's disk file is renamed"
	local -a spec=(--diskspec "${qdev},snapshot=external,file=${pulled}")

	# snapshot=no for every other disk: a lone --diskspec does not stop libvirt
	# snapshotting the rest of the domain. --no-metadata, so nothing is left in
	# libvirt's snapshot list for a later stage to trip over.
	while read -r other; do
		[ -n "$other" ] || continue
		[ "$other" = "$qdev" ] && continue
		spec+=(--diskspec "${other},snapshot=no")
	done < <(domain_disk_devs "$SOURCE_URI" "$SOURCE_DOMAIN")

	if ! out="$(virsh_uri "$SOURCE_URI" snapshot-create-as --domain "$SOURCE_DOMAIN" --name vmsync-bench-pulled \
		--disk-only --atomic --no-metadata "${spec[@]}" 2>&1)" ||
		! out="$(virsh_uri "$SOURCE_URI" blockpull "$SOURCE_DOMAIN" "$qdev" --wait 2>&1)"; then
		ungraded_row "$sc" "$label" SKIP "could not snapshot and pull $qdev: $(printf '%s' "$out" | tr '\n,' ' ;' | cut -c1-200)"
	elif [ "$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$qdev")" != "$pulled" ] ||
		[ "$(disk_backing_depth "$SOURCE_URI" "$SOURCE_DOMAIN" "$qdev")" != 0 ]; then
		ungraded_row "$sc" "$label" SKIP "the pull did not leave $qdev on $pulled alone, so its file was not renamed"
	else
		bench_sync "$sc" renamed -verify=fast
		if bench_sync_ok && grep_q 'starting incremental pull backup' "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "$label" "$ok" \
			"exit=$RUN_RC. A blockpull on the source now costs a full copy of the VM, and stops replication until somebody runs -reinit. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
		if target_file_exists "$(basename "$qfile")" && ! target_file_exists "$(basename "$pulled")"; then ok=0; else ok=1; fi
		fo_check "$sc" "and the replica keeps the file its definition names" "$ok" \
			"the replica of $qdev is not $(basename "$qfile") alone in the replica's disk directory on $TARGET_HOST. A second file means a full copy was made under the new name; a renamed one leaves the definition naming a file that is gone until the run ends"
	fi

	# The name back, whatever happened above. Two states to leave from: a pull
	# that did not happen leaves the overlay on top of the old file, and a
	# commit folds it back in. A pull that did happen leaves the old file out of
	# the chain and in the way, so it is removed and the disk copied onto its
	# name.
	if [ "$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$qdev")" != "$qfile" ]; then
		if [ "$(disk_backing_depth "$SOURCE_URI" "$SOURCE_DOMAIN" "$qdev")" != 0 ]; then
			virsh_uri "$SOURCE_URI" blockcommit "$SOURCE_DOMAIN" "$qdev" --active --pivot --wait >/dev/null 2>&1 || true
		else
			run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "rm -f '$qfile'" >/dev/null 2>&1 || true
			virsh_uri "$SOURCE_URI" blockcopy "$SOURCE_DOMAIN" "$qdev" "$qfile" --wait --pivot --transient-job >/dev/null 2>&1 || true
		fi
	fi
	if [ "$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$qdev")" != "$qfile" ]; then
		# The stage's trap deletes IGNORE_DISK_FILE after detaching the disk, so
		# it has to name the file the disk is really on.
		IGNORE_DISK_FILE="$pulled"
		run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "rm -f '$qfile'" >/dev/null 2>&1 || true
		return 1
	fi
	run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "rm -f '$pulled'" >/dev/null 2>&1 || true
	return 0
}

# ignore_disk_aside_phase SCENARIO SRC_DISK_DIR -- 28g: the replica file of a
# disk that stops being copied.
#
# A pair that replicated a disk and then excludes it leaves a full-size file on
# the DR host that no later run asks about: every per-disk step iterates the
# disks being copied, and the leftover reporting recognises a displaced set only
# by the `<base>.vmsync-replaced-<unix>` shape, which a file still under the
# ordinary disk name does not have.
#
# ON A DISK THIS PHASE PLANTS, never one the fixture already had. Excluding
# somebody's own disk renames its replica aside and writes the next checkpoints
# without a bitmap for it (StartBackup takes the FILTERED disk list), so
# the only way back is a full re-copy -- a thing no test may do to a disk it was
# merely given. The planted disk is the bench's to break, and deleting it
# afterwards costs the fixture nothing.
#
# BEFORE the raw plant, for two reasons that both come from the fixture. There
# is one spare pcie-root-port on the rigs this runs on, so the two plants cannot
# coexist; and an excluded disk that is still attached when a FLAGLESS sync runs
# rejoins the replicated set with no replica file under the ordinary name, which
# vmsync refuses ("this replica's disk for ... is missing from the target"). 28f
# ends the stage with exactly that flagless sync, so this phase has to be done
# and detached before it, not after.
#
# It stands down instead of returning from the stage: every check here is about
# the aside, and none of them is a precondition for the refusal the stage is
# named after.
ignore_disk_aside_phase() {
	local sc="$1" src_disk_dir="$2"
	local ok err qdev=vdy qfile qbase

	# TARGET_DISK_PATH IS NOT OPTIONAL HERE, and the lesser reason is that both
	# target readers below compose their path from it: empty, they glob at the
	# filesystem root, where "no longer under the ordinary name" passes for a
	# reason that is not about vmsync at all.
	#
	# The reason that makes it a refusal rather than a nicety is the -reinit
	# this phase has to run. With no TARGET_DISK_PATH the replica's disk
	# resolves to the SOURCE's own file, and a reinit deletes it -- so a phase
	# that went ahead would destroy the fixture it is testing. Stage 19 refuses
	# the same configuration for the same reason; stage 28 has no precondition
	# on it, so this one is the phase's own.
	if [ -z "${TARGET_DISK_PATH:-}" ]; then
		log "   SKIP 28g: no TARGET_DISK_PATH, so the replica's disk directory is not known and every check below would be asked of the filesystem root"
		results_row "$CSV" "$sc" aside "" "" "" "" "" "" "SKIP needs TARGET_DISK_PATH"
		return 0
	fi
	if source_dev_attached "$qdev"; then
		log "   SKIP 28g: $SOURCE_DOMAIN already has a disk at $qdev, which is the name this phase plants under"
		results_row "$CSV" "$sc" aside "" "" "" "" "" "" "SKIP $qdev is taken"
		return 0
	fi

	qfile="$src_disk_dir/vmsync-bench-aside-disk.qcow2"
	qbase="$(basename "$qfile")"
	# A name no fixture disk can share, and none that is a prefix of another:
	# target_aside_count globs on it, so a base that prefixed a fixture disk's
	# would count that disk's displaced sets as this one's.
	if ! err="$(run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "qemu-img create -f qcow2 '$qfile' 8M" 2>&1)"; then
		err="$(printf '%s' "$err" | tr '\n' ' ')"
		log "   SKIP 28g: could not create $qfile on $SOURCE_HOST: $err"
		results_row "$CSV" "$sc" aside "" "" "" "" "" "" "SKIP could not create the qcow2 file: $err"
		return 0
	fi
	# --subdriver qcow2 is what puts <driver type='qcow2'/> in the definition,
	# which is the only thing that makes vmsync treat the disk as replicable --
	# and source_qcow_devs read the same attribute, so the assertion below is
	# asked of the document the engine reads.
	#
	# No PCIe-port hint on this failure, unlike the raw plant's: by the time
	# this runs nothing has been planted yet, so a full set of root ports is
	# still the raw plant's to report, from the one place that explains it.
	if ! err="$(virsh_uri "$SOURCE_URI" attach-disk "$SOURCE_DOMAIN" "$qfile" "$qdev" --subdriver qcow2 --persistent 2>&1)"; then
		err="$(printf '%s' "$err" | tr '\n' ' ')"
		log "   SKIP 28g: could not attach $qfile to $SOURCE_DOMAIN as $qdev: $err"
		results_row "$CSV" "$sc" aside "" "" "" "" "" "" "SKIP could not attach the qcow2 disk: $err"
		run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "rm -f '$qfile'" >/dev/null 2>&1 || true
		return 0
	fi
	# The same two globals the raw plant uses, so the stage's trap restores this
	# disk too: it keys on IGNORE_DISK_PLANTED and stands down when nothing is
	# planted, which is what lets one handler serve two plants in turn.
	IGNORE_DISK_PLANTED="$qdev"
	IGNORE_DISK_FILE="$qfile"
	log "   the fixture now carries a qcow2 $qdev at $qfile on $SOURCE_HOST"

	if source_qcow_devs | grep_q -x "$qdev"; then ok=0; else ok=1; fi
	fo_check "$sc" "the planted qcow2 disk is one vmsync will replicate" "$ok" \
		"$qdev is not among the source's qcow2 disks after the attach, so nothing below would be testing a disk that was ever being copied"

	if [ "$ok" = 0 ]; then
		# A REINIT, not an ordinary sync, and this is the engine's own remedy
		# rather than a convenience: an incremental run stats every replicated
		# disk on the target and a disk attached after the pair was built has no
		# replica file, so the run is refused with "an incremental sync cannot
		# recreate a base image". -reinit is the only thing that drops the chain
		# and copies every disk from scratch, the new one included.
		bench_sync "$sc" aside-adopt -reinit
		if bench_sync_ok; then ok=0; else ok=1; fi
		fo_check "$sc" "a reinit takes the newly attached disk into the pair" "$ok" \
			"exit=$RUN_RC on the -reinit that has to create $qbase on the target. $(log_reason "$RUN_LOG")$(bench_sync_hint)"

		if [ "$ok" = 0 ]; then
			# The reinit renamed every EXISTING replica disk aside on its way
			# through -- rename is the default replaced-disk action -- so the
			# count assertion at the end of this phase would see those as well.
			# This is the call site sweep_replaced_disks' own doc describes, and
			# the last moment it can reach them: once the planted disk is
			# excluded its replica entry names the SOURCE's path, and the sweep
			# builds its glob from the replica's own disk paths.
			sweep_replaced_disks

			if target_file_exists "$qbase"; then ok=0; else ok=1; fi
			fo_check "$sc" "the adopted disk has a replica file of its own" "$ok" \
				"no $qbase in the replica's disk directory on $TARGET_HOST, so there is nothing for the exclusion below to displace and every check after this one would pass on an absence"
		fi
	fi

	# The source's disk file renamed under its replica, asked while the planted
	# disk is still one this pair copies. ignore_disk_renamed_phase says why it
	# has to hand the file name back as it found it.
	if [ "$ok" = 0 ] && ! ignore_disk_renamed_phase "$sc" "$qdev" "$qfile"; then
		ok=1
		ungraded_row "$sc" "a sync excluding a previously replicated disk succeeds" SKIP "the planted disk's file name could not be put back after the rename checks, and the exclusion looks for the replica by that name"
	fi

	if [ "$ok" = 0 ]; then
		bench_sync "$sc" aside -ignore-disk="$qdev"
		if bench_sync_ok; then ok=0; else ok=1; fi
		fo_check "$sc" "a sync excluding a previously replicated disk succeeds" "$ok" \
			"exit=$RUN_RC with -ignore-disk=$qdev. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
	fi

	if [ "$ok" = 0 ]; then
		# The ordinary name must be GONE and an aside must exist: a file left
		# under the ordinary name is the orphan this closes, and no aside at all
		# means nothing was displaced.
		if target_file_exists "$qbase"; then ok=1; else ok=0; fi
		fo_check "$sc" "its replica file no longer sits under the ordinary disk name" "$ok" \
			"$qbase is still in the replica's disk directory on $TARGET_HOST, which is the unreported full-size orphan this check exists for"

		if target_file_exists "${qbase}.vmsync-replaced-"'*'; then ok=0; else ok=1; fi
		fo_check "$sc" "it was renamed aside rather than deleted" "$ok" \
			"no ${qbase}.vmsync-replaced-* on $TARGET_HOST -- it is the last replica of a disk somebody has just said they manage another way, so it must go where an operator can still find it"

		# REPORTED, and on this run rather than the next: an aside nothing names
		# is the same orphan under a different spelling.
		if grep_q "displaced sets beside the replica" "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "and the run that made it reports it as a displaced set" "$ok" \
			"$RUN_LOG does not report a displaced set on the run that created one"

		# AND ON EVERY LATER RUN. The sweep attributes a set by a base name the
		# replica owns, and after the rename that base is in neither the
		# definition nor the disk list -- so a set reported once and then lost is
		# one -reclaim-leftovers-after can never reap.
		#
		# While the disk is still ATTACHED and the flag still names it: the
		# engine refuses a run whose -ignore-disk names a dev the source does not
		# declare, so this claim cannot be asked after the teardown below.
		bench_sync "$sc" aside-again -ignore-disk="$qdev"
		if grep_q "displaced sets beside the replica" "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "a later run still attributes the set to this replica" "$ok" \
			"the next run no longer reports the displaced set, so nothing will ever reclaim it. $(log_reason "$RUN_LOG")"

		# And no SECOND aside: the ordinary name is gone, so there is nothing
		# left to displace and every run must not make another.
		if [ "$(target_aside_count "$qbase")" = 1 ]; then ok=0; else ok=1; fi
		fo_check "$sc" "and makes no second aside of the same disk" "$ok" \
			"there are $(target_aside_count "$qbase") asides of $qbase; a run that displaces an already-displaced disk would make one per run"
	fi

	# Every path out, including the stood-down ones: the disk goes back and the
	# files it left go with it.
	#
	# The target side is removed HERE and by nothing else. Once the disk is
	# detached the aside is unattributable for good -- the engine matches a
	# displaced set against the replica's own disk paths, and this disk is in
	# neither the source's definition nor the flags any more -- so no run, no
	# -reinit and no -reclaim-leftovers-after will ever report or reap it. The
	# ordinary name is swept too, for the paths above that stood down before the
	# exclusion renamed it.
	ignore_disk_restore
	run_shell_on "$TARGET_HOST" no "rm -f '${TARGET_DISK_PATH}/${qbase}' ${TARGET_DISK_PATH}/${qbase}.vmsync-replaced-*" >/dev/null 2>&1 || true
	return 0
}

stage_ignore_disk() {
	log "=== Stage 28: a disk vmsync cannot replicate is refused, not skipped ==="
	local sc=ignore-disk ok out dev="vdz" meta dropped_rec
	IGNORE_DISK_PLANTED=""
	IGNORE_DISK_FILE=""
	IGNORE_DISK_PLANT_STATE=""

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" "$sc" dryrun DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi
	if [ -z "${SOURCE_HOST:-}" ]; then
		warn "SKIP stage 28: needs SOURCE_HOST in $CONF -- it creates a raw disk file on the source host and attaches it to $SOURCE_DOMAIN."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP no SOURCE_HOST"
		return 0
	fi
	stage_needs_target_shutoff "$CSV" "$sc" "stage ignore-disk" || return 0

	# A fixture that ALREADY has one: planting a second would leave two to
	# clean up and make every assertion below ambiguous about which disk the
	# refusal was for.
	local existing
	existing="$(source_nonqcow_devs | tr '\n' ' ' | sed 's/ $//')"
	if [ -n "$existing" ]; then
		warn "SKIP stage 28: $SOURCE_DOMAIN already carries a disk vmsync cannot replicate ($existing). This stage plants its own and would leave two. Every other stage's syncs are refused while that disk is attached -- remove it, or set BENCH_SYNC_ARGS to name it in -ignore-disk."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP the source already has a non-qcow2 disk: $existing"
		return 0
	fi
	if source_qcow_devs | grep_q -x "$dev"; then
		warn "SKIP stage 28: $SOURCE_DOMAIN already has a disk at $dev, which is the name this stage plants under."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP $dev is taken"
		return 0
	fi

	# DO NOT PLANT A DISK THIS FIXTURE CANNOT GIVE BACK -- the one precondition
	# this stage used to leave unchecked, and the one that cost a whole run.
	local plant_rc=0
	ignore_disk_plantable || plant_rc=$?
	if [ "$plant_rc" = 2 ]; then
		warn "SKIP stage 28: $SOURCE_DOMAIN is '$IGNORE_DISK_PLANT_STATE', but every sync in this stage needs a running source -- vmsync refuses an inactive one before it looks at any disk, so the refusals this stage asserts would be that refusal instead of the one it is testing."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP source domain not running"
		return 0
	fi
	if [ "$plant_rc" != 0 ]; then
		warn "SKIP stage 28: $SOURCE_DOMAIN is running but has no org.qemu.guest_agent channel, so a disk attached to it cannot be detached again -- the guest has to acknowledge the hot-unplug and there is nobody in there to do it. Planting one anyway would leave it in the live definition, where it refuses every sync in this run AND the next, since only a stop clears it. Give the fixture an agent channel, or set PROBE_MAY_STOP_SOURCE=yes to let the teardown stop the domain and clear it."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP the fixture cannot give a planted disk back"
		return 0
	fi

	# --- plant it -----------------------------------------------------------
	#
	# --persistent, which is live AND config, and it matters: the engine
	# refuses on the LIVE domain XML while the agent's inventory reads the
	# persistent one. A --config-only attach would make the refusal invisible
	# to this stage and a --live-only one invisible to the next run.
	# Beside the SOURCE's own disks, not under TARGET_DISK_PATH: that directory
	# belongs to the other host and need not exist here at all. The source's
	# own disk directory is, by construction, one this libvirt and its qemu can
	# already open -- which a generic scratch path is not, since a file root
	# owns 0644 in /var/tmp is one a qemu running as another user cannot write.
	local src_disk_dir
	src_disk_dir="$(dirname "$(source_disk_path "$(source_qcow_devs | sed -n 1p)")")"
	if [ -z "$src_disk_dir" ] || [ "$src_disk_dir" = "." ]; then
		warn "SKIP stage 28: could not work out which directory $SOURCE_DOMAIN's disks live in, so there is nowhere to put the raw disk this stage plants."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP no source disk directory"
		return 0
	fi
	# Armed before the FIRST plant and left armed for the second: both are
	# restored by this one handler, which keys on IGNORE_DISK_PLANTED.
	#
	# `|| true` because errexit is live inside a trap body: the dispatcher's
	# `stage_ignore_disk || stage_rc=$?` suppresses it for the stage, not for
	# this, so one fallible line in ignore_disk_restore would end the whole run
	# -- before announce_stage_verdict, generate_report and final_verdict, which
	# is a 28-stage run reporting no verdict at all. The body already verifies
	# its own outcome rather than trusting any single command's status.
	trap 'ignore_disk_restore || true' RETURN EXIT

	# 28g first, on its own planted qcow2 disk. Its own doc says why it cannot
	# wait until after the raw one: the fixture has one spare root port, and the
	# flagless sync 28f ends the stage with is refused while an excluded disk is
	# still attached.
	ignore_disk_aside_phase "$sc" "$src_disk_dir"

	# Re-read after it, because its restore is allowed to stop and start the
	# source to clear a live-only leftover. A --persistent attach to a SHUT-OFF
	# domain SUCCEEDS, and vmsync refuses an inactive source before it looks at
	# any disk -- so without this the refusal 28a asserts would be a refusal of
	# the domain's state, passing for a reason that has nothing to do with the
	# raw disk the stage is named after.
	local plant_state
	plant_state="$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)"
	if [ "$plant_state" != running ]; then
		warn "SKIP stage 28: $SOURCE_DOMAIN is '$plant_state' after the aside phase, and every refusal below needs a running source -- vmsync refuses an inactive one before it looks at any disk. Start it by hand ('virsh -c $SOURCE_URI start $SOURCE_DOMAIN') and run the stage again."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP source domain not running after the aside phase"
		# EXIT only, like the stand-downs below it: RETURN stays armed so a disk
		# the aside phase could not give back is still tried once more on the way
		# out, and stands down by itself when there is nothing planted.
		trap - EXIT
		return 0
	fi

	IGNORE_DISK_FILE="$src_disk_dir/vmsync-bench-ignore-disk.raw"
	local attach_err
	if ! attach_err="$(run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "qemu-img create -f raw '$IGNORE_DISK_FILE' 8M" 2>&1)"; then
		# qemu-img's own words in the ROW and not only in the warn, for the
		# same reason the attach branch below carries virsh's: "could not
		# create the raw file" cannot tell a full filesystem from a directory
		# root may not write to from a qemu-img that is not installed, and the
		# warn exists only in the operator's scrollback. report.md is what
		# survives the run, and a stage that stood down for a reason nobody
		# can read afterwards has to be run again to find out why.
		attach_err="$(printf '%s' "$attach_err" | tr '\n' ' ')"
		warn "SKIP stage 28: could not create $IGNORE_DISK_FILE on $SOURCE_HOST: $attach_err"
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP could not create the raw file: $attach_err"
		trap - EXIT
		return 0
	fi
	# virsh's own words, carried into the stand-down reason. "could not attach"
	# alone cannot tell a permissions problem from a machine type whose bus has
	# no hotplug -- and the second is a property of the FIXTURE that an
	# operator can fix, so it has to reach them.
	if ! attach_err="$(virsh_uri "$SOURCE_URI" attach-disk "$SOURCE_DOMAIN" "$IGNORE_DISK_FILE" "$dev" --subdriver raw --persistent 2>&1)"; then
		attach_err="$(printf '%s' "$attach_err" | tr '\n' ' ')"
		# The hint only where it applies: appended to every failure it reads as
		# a non-sequitur beside "target 'vdz' duplicated".
		local attach_hint=""
		case "$attach_err" in
		*hotplug*) attach_hint=" -- this fixture's machine type has no bus that can take a disk while the domain runs; q35 with a free pcie-root-port can." ;;
		*)
			# The common q35 refusal, and the one the case above cannot catch:
			# "no more available PCI slots" is not a hotplug-support error, and
			# it is the daemon's own prose, so it arrives translated. Asked of
			# the topology instead. Only rc 0 earns the hint -- rc 1 is a free
			# port, rc 2 a definition that could not be read, and neither says
			# the ports are the problem.
			if source_pcie_ports_full; then
				# No commas: results_row rewrites them as semicolons to keep
				# the CSV field intact, which is why the hint above is written
				# without any either.
				attach_hint=" -- every pcie-root-port on $SOURCE_DOMAIN already has a device and a root port cannot be hot-added. A virtio disk therefore has nowhere to go: add another <controller type='pci' model='pcie-root-port'/> to its definition and cold-restart it (a guest reboot keeps the same qemu and will not pick it up)."
			fi
			;;
		esac
		warn "SKIP stage 28: could not attach $IGNORE_DISK_FILE to $SOURCE_DOMAIN as $dev: $attach_err$attach_hint"
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP could not attach the raw disk: $attach_err$attach_hint"
		run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "rm -f '$IGNORE_DISK_FILE'" >/dev/null 2>&1 || true
		trap - EXIT
		return 0
	fi
	IGNORE_DISK_PLANTED="$dev"
	# The plant is the fixture, so it is asserted rather than assumed: an
	# attach that reported success and produced nothing would make every
	# refusal below pass for the wrong reason (no disk, no refusal).
	if source_nonqcow_devs | grep_q -x "$dev"; then ok=0; else ok=1; fi
	fo_check "$sc" "the planted raw disk is visible in the source's definition" "$ok" \
		"$dev is not among the source's non-qcow2 disks after the attach, so nothing below would be testing a refusal"
	if [ "$ok" != 0 ]; then
		# The RETURN trap still detaches the disk on the way out. Clearing the
		# EXIT half is what stops the rest of the run inheriting it: the next
		# stage to set its own EXIT trap would replace this one, and the detach
		# would be lost with it.
		trap - EXIT
		return 0
	fi
	# A plain line, not log_state: that one prints a bitmap probe's evidence
	# and needs the probe stages' own context. Nothing here is about bitmaps.
	log "   the fixture now carries a raw $dev at $IGNORE_DISK_FILE on $SOURCE_HOST"

	# --- 28a: the refusal ---------------------------------------------------
	bench_sync "$sc" refused
	if [ "$RUN_RC" != 0 ]; then ok=0; else ok=1; fi
	fo_check "$sc" "a sync is refused while the source has an unnamed raw disk" "$ok" \
		"the run exited 0 with a raw $dev on $SOURCE_DOMAIN -- the replica is missing that disk and reported success, which is the defect this stage exists for. $(log_reason "$RUN_LOG")"

	# NAMED, not merely refused. A refusal that does not say which disk, in
	# what format, leaves an operator reading it as a vmsync defect rather
	# than as a fact about their domain.
	ok=1
	if grep_q "$dev" "$RUN_LOG" && grep_q "format raw" "$RUN_LOG"; then ok=0; fi
	fo_check "$sc" "the refusal names the disk and its format" "$ok" \
		"no mention of both '$dev' and 'format raw' in $RUN_LOG"

	ok=1
	if grep_q -- "-ignore-disk" "$RUN_LOG" && grep_q -- "-drop-disk" "$RUN_LOG"; then ok=0; fi
	fo_check "$sc" "the refusal offers both flags" "$ok" \
		"the refusal in $RUN_LOG does not name both -ignore-disk and -drop-disk, so it says what is wrong and not what to do"

	# --- 28b: a transposed name ---------------------------------------------
	#
	# ERROR INJECTION. The mistake an operator actually makes, and the one
	# that must not silently do nothing: with vzd accepted, vdz would stay
	# unaccounted and the run would refuse for the very disk they excluded.
	bench_sync "$sc" typo -ignore-disk=vzd
	if [ "$RUN_RC" != 0 ]; then ok=0; else ok=1; fi
	fo_check "$sc" "a device the domain does not have is refused" "$ok" \
		"the run accepted -ignore-disk=vzd for a domain whose disks do not include it"
	ok=1
	if grep_q "no such disk" "$RUN_LOG"; then ok=0; fi
	fo_check "$sc" "and the refusal lists the devices it does have" "$ok" \
		"no 'no such disk' in $RUN_LOG, so the operator is not told what to write instead"

	# --- 28c: both flags on one disk ----------------------------------------
	bench_sync "$sc" conflict -ignore-disk="$dev" -drop-disk="$dev"
	if [ "$RUN_RC" != 0 ]; then ok=0; else ok=1; fi
	fo_check "$sc" "the same disk in both flags is refused" "$ok" \
		"the run accepted $dev in both -ignore-disk and -drop-disk, so one of the two did nothing"

	# --- 28d: -ignore-disk lets it through ----------------------------------
	bench_sync "$sc" ignored -ignore-disk="$dev"
	if bench_sync_ok; then ok=0; else ok=1; fi
	fo_check "$sc" "-ignore-disk lets the sync through" "$ok" \
		"exit=$RUN_RC with -ignore-disk=$dev. $(log_reason "$RUN_LOG")$(bench_sync_hint)"

	if [ "$ok" = 0 ]; then
		# THE DIFFERENCE BETWEEN THE TWO FLAGS, read off the replica itself.
		# -ignore-disk means vmsync touched the disk in no way, so the element
		# is still there -- which is what makes the replica usable where the
		# target provides that storage by other means.
		if virsh_uri "$TARGET_URI" dumpxml --inactive "$TARGET_DOMAIN" 2>/dev/null | grep_q "dev='$dev'"; then ok=0; else ok=1; fi
		fo_check "$sc" "an ignored disk stays in the replica's definition" "$ok" \
			"$TARGET_DOMAIN's definition has no $dev after -ignore-disk, which is what -drop-disk is for"

		meta="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" ignored_disks)"
		if [ "$meta" = "$dev" ]; then ok=0; else ok=1; fi
		fo_check "$sc" "and the replica records that it is deliberately partial" "$ok" \
			"ignored_disks is '$meta', want '$dev'. During a failover the replica's own metadata is all there is, and without it a replica missing a disk reports a recent checkpoint and failure_count 0"

		# The mirror of 28e's move check, and untested until now: a run that
		# named only -ignore-disk must leave dropped_disks absent. Free, in
		# that it reads the same definition the check above just read.
		meta="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" dropped_disks)"
		if [ -z "$meta" ]; then ok=0; else ok=1; fi
		fo_check "$sc" "and records nothing in dropped_disks" "$ok" \
			"dropped_disks reads '$meta' after a run that passed only -ignore-disk, so the replica claims an arrangement nobody asked for"

		# --- 28d-again: the same flag a SECOND time -----------------------
		#
		# IDEMPOTENCE, which is not free here. The replica's definition is
		# rebuilt from the SOURCE's live XML on every successful sync -- one
		# unconditional DefineDomain at the end of each run -- so the element
		# and the record are re-derived each time rather than inherited. A
		# change that made either first-run-only would leave run 2 of a
		# long-standing pair describing a complete replica of a partial one,
		# and no other check in this stage looks twice.
		bench_sync "$sc" ignored-again -ignore-disk="$dev"
		if bench_sync_ok; then ok=0; else ok=1; fi
		fo_check "$sc" "a second -ignore-disk run still succeeds" "$ok" \
			"exit=$RUN_RC on the second consecutive -ignore-disk=$dev. $(log_reason "$RUN_LOG")$(bench_sync_hint)"

		if [ "$ok" = 0 ]; then
			if virsh_uri "$TARGET_URI" dumpxml --inactive "$TARGET_DOMAIN" 2>/dev/null | grep_q "dev='$dev'"; then ok=0; else ok=1; fi
			fo_check "$sc" "and the ignored disk is still in the replica's definition" "$ok" \
				"$dev left $TARGET_DOMAIN's definition on the second run, so the element survives one sync and not two"

			meta="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" ignored_disks)"
			if [ "$meta" = "$dev" ]; then ok=0; else ok=1; fi
			fo_check "$sc" "and ignored_disks still records it" "$ok" \
				"ignored_disks is '$meta' after the second -ignore-disk=$dev run, want '$dev'. A record that survives one sync and not two is worse than none: the replica reads as complete from the second run onwards"
		fi
	fi

	# --- 28e: -drop-disk removes it -----------------------------------------
	bench_sync "$sc" dropped -drop-disk="$dev"
	if bench_sync_ok; then ok=0; else ok=1; fi
	fo_check "$sc" "-drop-disk lets the sync through" "$ok" \
		"exit=$RUN_RC with -drop-disk=$dev. $(log_reason "$RUN_LOG")$(bench_sync_hint)"

	if [ "$ok" = 0 ]; then
		if virsh_uri "$TARGET_URI" dumpxml --inactive "$TARGET_DOMAIN" 2>/dev/null | grep_q "dev='$dev'"; then ok=1; else ok=0; fi
		fo_check "$sc" "a dropped disk is gone from the replica's definition" "$ok" \
			"$TARGET_DOMAIN's definition still names $dev after -drop-disk, so the replica points at a file on the SOURCE host that nothing replicated"

		dropped_rec="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" dropped_disks)"
		if [ "$dropped_rec" = "$dev" ]; then ok=0; else ok=1; fi
		fo_check "$sc" "and dropped_disks records it" "$ok" \
			"dropped_disks is '$dropped_rec', want '$dev'"

		# The previous run's field has to be gone, not merely stale: a dev
		# moved from one flag to the other must move in the record too, or the
		# replica claims an arrangement it does not have.
		#
		# BOTH fields in one check, because an empty ignored_disks is what a
		# move and a vmsync that records nothing at all look like alike -- so
		# `[ -z "$meta" ]` on its own passes against an engine that writes
		# neither field, which is the one outcome this check must not bless.
		meta="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" ignored_disks)"
		if [ -z "$meta" ] && [ "$dropped_rec" = "$dev" ]; then ok=0; else ok=1; fi
		fo_check "$sc" "moving a disk between the flags moves it in the record" "$ok" \
			"after a run that passed only -drop-disk, ignored_disks reads '$meta' (want empty) and dropped_disks reads '$dropped_rec' (want '$dev')"

		# THE TRIPWIRE. Removing one <disk> drops the counts of disk, driver,
		# source, target and usually address and alias, so a baseline taken
		# from the untouched source would log the configuration-loss warning
		# on every successful run of such a pair -- training operators out of
		# believing the one alarm that guards the replica's definition.
		if grep_q "dropped configuration" "$RUN_LOG"; then ok=1; else ok=0; fi
		fo_check "$sc" "dropping a disk does not trip the configuration-loss alarm" "$ok" \
			"$RUN_LOG carries 'something in the patching path has dropped configuration' on a successful -drop-disk run. That alarm is the only guard on the replica's definition, and one that cries on every ordinary run of a deliberately partial pair is one nobody reads"

		# --- 28e-again: the same drop a SECOND time -----------------------
		#
		# The removal is re-applied from the source's document every run, never
		# remembered: it is gated only on a non-empty -drop-disk set, and the
		# configuration-loss baseline is rebuilt minus that set each time. So
		# run 2 must be as quiet as run 1, and the two ways it could go wrong
		# are opposite -- the disk back in the definition, or still gone but
		# measured against an untouched baseline so the alarm cries.
		bench_sync "$sc" dropped-again -drop-disk="$dev"
		if bench_sync_ok; then ok=0; else ok=1; fi
		fo_check "$sc" "a second -drop-disk run still succeeds" "$ok" \
			"exit=$RUN_RC on the second consecutive -drop-disk=$dev. $(log_reason "$RUN_LOG")$(bench_sync_hint)"

		if [ "$ok" = 0 ]; then
			if virsh_uri "$TARGET_URI" dumpxml --inactive "$TARGET_DOMAIN" 2>/dev/null | grep_q "dev='$dev'"; then ok=1; else ok=0; fi
			fo_check "$sc" "and the dropped disk has not come back" "$ok" \
				"$dev is in $TARGET_DOMAIN's definition again after a second -drop-disk=$dev run, pointing at a file on the SOURCE host that nothing replicated"

			dropped_rec="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" dropped_disks)"
			if [ "$dropped_rec" = "$dev" ]; then ok=0; else ok=1; fi
			fo_check "$sc" "and dropped_disks still records it" "$ok" \
				"dropped_disks is '$dropped_rec' after the second -drop-disk=$dev run, want '$dev'"

			if grep_q "dropped configuration" "$RUN_LOG"; then ok=1; else ok=0; fi
			fo_check "$sc" "and the second run is as quiet as the first" "$ok" \
				"the second -drop-disk run logs 'something in the patching path has dropped configuration', so a later run is taking its baseline from the untouched source"
		fi

		# --- 28h: the flag goes missing -----------------------------------
		#
		# THE QUESTION AN OPERATOR ACTUALLY ASKS: what happens on the next run
		# if the flag is lost -- an edited cron line, a wrapper that dropped an
		# argument. For a disk vmsync cannot replicate the answer is that the
		# run is refused before it does any work, and NOT because of the
		# record: nothing in vmsync reads ignored_disks or dropped_disks back,
		# so what refuses is the same unnamed-unreplicable-disk gate 28a
		# exercises. The record is a statement for a human and for this
		# harness, never an interlock, and a check that treated it as one
		# would be asserting something vmsync does not promise.
		#
		# Deliberately reading the record after a run that FAILED, which this
		# stage does nowhere else: the whole point is that a refused run
		# changed nothing, so the previous run's record must still stand. Both
		# fields together, because "the engine stopped writing them" and "the
		# refused run retracted them" look identical in either one alone.
		bench_sync "$sc" withdrawn
		if [ "$RUN_RC" != 0 ]; then ok=0; else ok=1; fi
		fo_check "$sc" "withdrawing the flag is refused, not silently honoured" "$ok" \
			"the run exited 0 with $dev attached and neither flag passed, so the pair quietly stopped being the deliberately partial one its own metadata describes"

		if [ "$ok" = 0 ]; then
			if virsh_uri "$TARGET_URI" dumpxml --inactive "$TARGET_DOMAIN" 2>/dev/null | grep_q "dev='$dev'"; then ok=1; else ok=0; fi
			fo_check "$sc" "and the refused run left the replica's definition alone" "$ok" \
				"$dev is back in $TARGET_DOMAIN's definition after a run that was refused, so something wrote that definition before the gate that refused it"

			dropped_rec="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" dropped_disks)"
			meta="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" ignored_disks)"
			if [ "$dropped_rec" = "$dev" ] && [ -z "$meta" ]; then ok=0; else ok=1; fi
			fo_check "$sc" "and left the last successful run's record intact" "$ok" \
				"after a refused run, dropped_disks reads '$dropped_rec' (want '$dev') and ignored_disks reads '$meta' (want empty). The record is as of the last SUCCESSFUL sync, and a run that was refused must not be able to retract it"
		fi
	fi

	# --- 28f: the fixture comes back ----------------------------------------
	#
	# Through the same restore the teardown uses, so this also proves the
	# teardown works: a stage that left the raw disk attached would have every
	# later stage refusing its syncs with nothing naming the cause.
	ignore_disk_restore
	if source_nonqcow_devs | grep_q -x "$dev"; then ok=1; else ok=0; fi
	fo_check "$sc" "detaching the planted disk restores the fixture" "$ok" \
		"$dev is still attached to $SOURCE_DOMAIN; every sync after this stage would be refused"

	if [ "$ok" = 0 ]; then
		bench_sync "$sc" lifted
		if bench_sync_ok; then ok=0; else ok=1; fi
		fo_check "$sc" "an ordinary sync works again once the disk is gone" "$ok" \
			"exit=$RUN_RC with no raw disk and no flags. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
	fi

	# BOTH halves, unlike the early returns above: 28f has just run the restore
	# explicitly, so leaving RETURN armed would run it a second time on the way
	# out -- warning twice and writing a second cleanup row for one leftover.
	# The early returns keep RETURN on purpose; it is what detaches for them.
	trap - RETURN EXIT
	return 0
}

# nobridge_sync SCENARIO PHASE ARGS... -- bench_sync with the bridge flags
# taken out of BENCH_SYNC_EXTRA.
#
# PAIRED WITH stage 29, which runs against a target that has no
# vmsync-bridge-helper. -compress and -netbuffer need that binary on that host:
# nbdbridge.CheckRemote refuses a bridged run without it and -no-checksum does
# not get past that refusal, so a stage testing the helperless path must not
# inherit one of them or every run fails for the wrong reason. Everything else
# in BENCH_SYNC_ARGS stays, because flags like -target-disk-owner=off are what
# make a sync work on a given rig at all.
#
# Filters on each call rather than preparing a global once: it is a handful of
# string comparisons next to a sync, and the alternative is a function with an
# ordering requirement nobody can see at the call site. The empty cases are
# spelled out for the reason bench_sync spells them out -- "${arr[@]}" on an
# empty array is an unbound variable under `set -u` on bash before 4.4.
nobridge_sync() {
	local scenario="$1" phase="$2"
	shift 2
	local -a keep=()
	local a
	if [ ${#BENCH_SYNC_EXTRA[@]} -gt 0 ]; then
		for a in "${BENCH_SYNC_EXTRA[@]}"; do
			case "$a" in
			-compress | -compress=* | -compress-level=* | -netbuffer | -netbuffer=* | -use-ssh) continue ;;
			esac
			keep+=("$a")
		done
	fi
	if [ ${#keep[@]} -gt 0 ]; then
		run_vmsync "$scenario" "$phase" "$@" "${keep[@]}"
	else
		run_vmsync "$scenario" "$phase" "$@"
	fi
}

# source_job_begin EXPORT -- start a pull backup on the source, exporting
# $TAMPER_DISK_DEV under that name. Nothing reads from it: it only has to be
# running.
source_job_begin() {
	local x="$RUN_DIR/source-job.xml"
	source_job_clean_scratch
	cat > "$x" <<XML
<domainbackup mode='pull'>
  <server transport='tcp' name='127.0.0.1' port='$SOURCE_JOB_PORT'/>
  <disks>
    <disk name='$TAMPER_DISK_DEV' backup='yes' type='file' exportname='$1'>
      <scratch file='$SOURCE_JOB_SCRATCH'/>
    </disk>
  </disks>
</domainbackup>
XML
	virsh_uri "$SOURCE_URI" backup-begin "$SOURCE_DOMAIN" --backupxml "$x" 2>&1
}

# source_job_export -- the export name of the job running on the source, or
# nothing when none is running.
source_job_export() {
	virsh_uri "$SOURCE_URI" backup-dumpxml "$SOURCE_DOMAIN" 2>/dev/null |
		sed -n "s/.*<disk name='$TAMPER_DISK_DEV'.* exportname='\([^']*\)'.*/\1/p" | head -1 || true
}

source_job_clean_scratch() {
	run_shell_on "$SOURCE_HOST" "$SOURCE_LOCAL" "rm -f '$SOURCE_JOB_SCRATCH'" >/dev/null 2>&1 || true
}

# source_job_end -- end the job this stage started and wait for libvirt to let
# go of it. Never called on a job the stage did not start.
source_job_end() {
	local i
	virsh_uri "$SOURCE_URI" domjobabort "$SOURCE_DOMAIN" >/dev/null 2>&1 || true
	for i in 1 2 3 4 5 6 7 8 9 10; do
		[ -n "$(source_job_export)" ] || break
		sleep 1
	done
	source_job_clean_scratch
}

# source_own_checkpoints -- vmsync's checkpoints on the source, oldest first as
# libvirt links them, one name a line.
source_own_checkpoints() {
	virsh_uri "$SOURCE_URI" checkpoint-list "$SOURCE_DOMAIN" --name --topological 2>/dev/null |
		grep '^vmsync-cpt-' || true
}

# source_checkpoint_drop NAME -- delete a checkpoint this stage planted on the
# source. Never called on one the stage did not create.
source_checkpoint_drop() {
	virsh_uri "$SOURCE_URI" checkpoint-delete "$SOURCE_DOMAIN" "$1" >/dev/null 2>&1 || true
}

# --- Stage 30: whose backup job is it ----------------------------------------
#
# THE CLAIM: vmsync aborts the backup job of a vmsync that died on this machine,
# and no other job. A domain runs one backup at a time and libvirt ends whatever
# is running without asking whose it is, so aborting the wrong one cancels
# another tool's backup with nothing to show for it on either side.
#
# The jobs are planted through virsh. What tells them apart is the export name,
# which is all vmsync has to go on too, so a planted job is as good as a real
# one -- and a real leftover would need a copy long enough to be killed in.
#
# AND ITS CHECKPOINTS, which are the other thing a backup tool leaves on the
# source. libvirt links every new checkpoint to whichever one was created last,
# so one of the tool's can sit between two of vmsync's. vmsync has to find the
# newer of its two through it (ListManagedChain), or the first sync that
# fails late stops every sync after it.
stage_source_job() {
	log "=== Stage 30: vmsync must only abort its own backup job ==="
	local sc=source-job ok out active
	local theirs="$TAMPER_DISK_DEV" cpt=vmsync-cpt-2510010000-dead-099003
	local elsewhere="vmsync-bench-other-host-$cpt-$TAMPER_DISK_DEV"
	# uname -n is what vmsync marks its own jobs with, on the machine it runs on.
	local leftover
	leftover="vmsync-$(uname -n)-$cpt-$TAMPER_DISK_DEV"

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" "$sc" dryrun DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi
	if [ -z "${SOURCE_HOST:-}" ] || [ -z "${TAMPER_DISK_DEV:-}" ]; then
		warn "SKIP stage 30: needs SOURCE_HOST and TAMPER_DISK_DEV in $CONF -- it starts backup jobs on the source, and cleans up their scratch file there."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP SOURCE_HOST/TAMPER_DISK_DEV unset"
		return 0
	fi
	if [ "$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)" != running ]; then
		warn "SKIP stage 30: $SOURCE_DOMAIN is not running, and only a running domain has backup jobs."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP source not running"
		return 0
	fi
	stage_needs_target_shutoff "$CSV" "$sc" "stage source-job" || return 0
	if virsh_uri "$SOURCE_URI" backup-dumpxml "$SOURCE_DOMAIN" >/dev/null 2>&1; then
		warn "SKIP stage 30: a backup job is already running on $SOURCE_DOMAIN. It may be a real one, so this stage does not touch it."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP a backup job is already running"
		return 0
	fi
	active="$(disk_source_path "$SOURCE_URI" "$SOURCE_DOMAIN" "$TAMPER_DISK_DEV")" || true
	if [ -z "$active" ]; then
		warn "SKIP stage 30: could not resolve $SOURCE_DOMAIN's active path for dev='$TAMPER_DISK_DEV'."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP source disk path unresolved"
		return 0
	fi
	SOURCE_JOB_SCRATCH="$(dirname "$active")/vmsync-bench-source-job.scratch"
	SOURCE_JOB_PORT=10799

	# The stage needs a pair whose syncs succeed, or no refusal below means
	# anything.
	bench_sync "$sc" baseline
	if ! bench_sync_ok; then
		warn "SKIP stage 30: the baseline sync failed, so a refusal below would prove nothing. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP baseline sync failed"
		return 0
	fi

	# --- 30a: another tool's backup -----------------------------------------
	if ! out="$(source_job_begin "$theirs")"; then
		warn "SKIP stage 30: libvirt refused the backup job this stage needs on $SOURCE_DOMAIN: $(printf '%s' "$out" | tr '\n' ' ' | cut -c1-200)"
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP no backup job could be started"
		source_job_clean_scratch
		return 0
	fi
	bench_sync "$sc" other-tool
	if [ "$RUN_RC" = 75 ]; then ok=0; else ok=1; fi
	fo_check "$sc" "a sync stands down while another tool's backup runs" "$ok" \
		"exit $RUN_RC, want 75. Anything else is counted: a failure climbs toward -reinit-after-failures, and a success claims a sync that did not happen. $(log_reason "$RUN_LOG")"
	# A rebuild is asked for too, because that is the verb that clears broken
	# state, and somebody else's running backup is not broken state.
	bench_sync "$sc" other-tool-reinit -reinit
	if [ "$RUN_RC" = 75 ]; then ok=0; else ok=1; fi
	fo_check "$sc" "and so does a -reinit" "$ok" \
		"exit $RUN_RC, want 75. $(log_reason "$RUN_LOG")"
	if [ "$(source_job_export)" = "$theirs" ]; then ok=0; else ok=1; fi
	fo_check "$sc" "and the other tool's backup is still running" "$ok" \
		"the job exporting '$theirs' is gone from $SOURCE_DOMAIN after a vmsync that had no business touching it"
	source_job_end

	# --- 30b: a vmsync on another machine -----------------------------------
	source_job_begin "$elsewhere" >/dev/null || true
	bench_sync "$sc" other-host
	ok=1
	if [ "$RUN_RC" = 75 ] && grep_q 'bench-other-host' "$RUN_LOG"; then ok=0; fi
	fo_check "$sc" "a sync stands down for a vmsync on another machine and names it" "$ok" \
		"exit $RUN_RC, want 75 with bench-other-host in the log. The run lock is a local file, so it says nothing about a vmsync running elsewhere. $(log_reason "$RUN_LOG")"
	if [ "$(source_job_export)" = "$elsewhere" ]; then ok=0; else ok=1; fi
	fo_check "$sc" "and that job is still running" "$ok" \
		"the job exporting '$elsewhere' is gone from $SOURCE_DOMAIN, so a live sync on another machine would have been cut off"
	source_job_end

	# --- 30c: what a killed vmsync leaves behind ----------------------------
	source_job_begin "$leftover" >/dev/null || true
	if [ "$(source_job_export)" != "$leftover" ]; then
		ungraded_row "$sc" "a sync clears the job of a vmsync that died here" SKIP "the leftover could not be planted"
	else
		bench_sync "$sc" leftover -verify=fast
		if bench_sync_ok; then ok=0; else ok=1; fi
		fo_check "$sc" "a sync clears the job of a vmsync that died here" "$ok" \
			"exit $RUN_RC. Nothing else ends that job, so every sync of $SOURCE_DOMAIN now fails until somebody runs domjobabort. $(log_reason "$RUN_LOG")"
		if grep_q 'left its backup job running' "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "and says so" "$ok" \
			"nothing in $RUN_LOG says a job was aborted on the source"
		if grep_q 'starting incremental pull backup' "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "and carries on incrementally" "$ok" \
			"the run after a killed one was not incremental, so a kill costs a full copy"
	fi
	source_job_end

	# --- 30d: another tool's checkpoint between two of vmsync's -------------
	# libvirt links a new checkpoint to whichever one was created last, so the
	# planted one ends up between the checkpoint of the last good sync and the
	# one the next run creates. -test=failure-define fails that run after its
	# copy, which leaves both of vmsync's on the source for the run after it to
	# put in order.
	local theirs_cpt=vmsync-bench-other-tool newest
	local between="a sync gets past another tool's checkpoint between two of its own"
	source_checkpoint_drop "$theirs_cpt"
	if ! out="$(virsh_uri "$SOURCE_URI" checkpoint-create-as "$SOURCE_DOMAIN" "$theirs_cpt" 2>&1)"; then
		ungraded_row "$sc" "$between" SKIP "the checkpoint could not be planted: $(printf '%s' "$out" | tr '\n,' ' ;' | cut -c1-200)"
		return 0
	fi
	bench_sync "$sc" between-failing "-test=$VMSYNC_TEST_FAILURE_DEFINE"
	newest="$(source_own_checkpoints | tail -1)"
	if [ "$RUN_RC" = 0 ] || [ "$(source_own_checkpoints | wc -l)" != 2 ] ||
		[ "$(virsh_uri "$SOURCE_URI" checkpoint-parent "$SOURCE_DOMAIN" "$newest" 2>/dev/null | tr -d '[:space:]')" != "$theirs_cpt" ]; then
		ungraded_row "$sc" "$between" SKIP "the failing run (exit $RUN_RC) did not leave two vmsync checkpoints with the planted one between them, so there is nothing to get past"
	else
		bench_sync "$sc" between-recovery -verify=fast
		if bench_sync_ok; then ok=0; else ok=1; fi
		fo_check "$sc" "$between" "$ok" \
			"exit $RUN_RC. A backup tool's checkpoint and one sync that failed late now stop every sync of $SOURCE_DOMAIN until somebody runs -reinit. $(log_reason "$RUN_LOG")"
		if grep_q 'starting incremental pull backup' "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "and that sync is incremental" "$ok" \
			"the run after the failed one was not incremental, so another tool's checkpoint costs a full copy"
	fi
	source_checkpoint_drop "$theirs_cpt"
	return 0
}

# --- Stage 29: a target with no vmsync-bridge-helper -------------------------
#
# THE CLAIM: vmsync is usable on an estate that has not deployed
# vmsync-bridge-helper, and is honest about what that costs.
#
# cmd/vmsync/helperrefusal.go keeps the list of what the helper is for -- six
# things refused without it, two more that degrade -- and this stage exists
# because that list is long enough that the first refusal an operator meets
# reads as "vmsync cannot be used without this binary". The pre-commit
# integrity check is the one that is ON BY DEFAULT, so it is the one they meet,
# and whether its refusal hands the decision over or takes it is exactly the
# difference between those two readings.
#
# Both halves are asserted: the refusal names the way past AND what the way
# past does not cover, and then the way past is actually taken -- twice, since
# a baseline nothing can extend is not a working sync.
#
# Stage 13g covers the OTHER refusal, the one a BRIDGED run gets from
# nbdbridge.CheckRemote. This stage is about running with no bridging at all,
# which is the configuration an estate without the helper actually has.
stage_no_helper() {
	log "=== Stage 29: a sync against a target with no vmsync-bridge-helper ==="
	local sc=no-helper ok ended helper
	# A path that cannot exist, rather than moving the real binary: the helper
	# belongs to the operator and a stage that renamed it would leave the rig
	# broken if the run died in between. vmsync treats absent and unreadable
	# alike, so pointing at nothing tests the same branch.
	local absent=/nonexistent/vmsync-bridge-helper

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" "$sc" dryrun DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi
	if [ -z "${TARGET_HOST:-}" ]; then
		warn "SKIP stage 29: needs TARGET_HOST in $CONF -- 29d asks the target whether the real helper is there, to compare a supervised run against the helperless ones."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP no TARGET_HOST"
		return 0
	fi
	stage_needs_target_shutoff "$CSV" "$sc" "stage no-helper" || return 0

	# --- 29a: refused, and the refusal hands the decision over --------------
	nobridge_sync "$sc" refused -bridge-helper-path "$absent"
	if [ "$RUN_RC" != 0 ]; then ok=0; else ok=1; fi
	fo_check "$sc" "a sync with no helper and no -no-checksum is refused" "$ok" \
		"the run exited 0 with no helper at $absent, so the integrity check that is on by default either did not run or ran without the binary that implements it. $(log_reason "$RUN_LOG")"

	# The refusal has to be what ENDED the run, not words that appear
	# somewhere in its log -- 13g's shape, and for the same reason.
	ended="$(grep -m1 'sync failed error=.*vmsync-bridge-helper' "$RUN_LOG" 2>/dev/null || true)"
	if [ -n "$ended" ]; then ok=0; else ok=1; fi
	fo_check "$sc" "and it is the helper that ended the run" "$ok" \
		"no 'sync failed error=...vmsync-bridge-helper' in $RUN_LOG, so this stage reached nothing it tests: either the run died earlier for an unrelated reason, or the check no longer needs the helper"

	# FOUR THINGS THE REFUSAL MUST SAY, each asserted on its own because each
	# was missing from a previous wording of it. An operator reading this line
	# is deciding whether to deploy a binary to every target they own, and a
	# refusal that states part of the picture has made that decision while
	# claiming to hand it over.
	if printf '%s' "$ended" | grep_q "integrity check"; then ok=0; else ok=1; fi
	fo_check "$sc" "the refusal says what THIS run needed the helper for" "$ok" \
		"the refusal never names the integrity check, so it reads as a property of vmsync rather than of this run's own flags. The line was: $ended"

	if printf '%s' "$ended" | grep_q -- "-no-checksum"; then ok=0; else ok=1; fi
	fo_check "$sc" "and names the flag that syncs without it" "$ok" \
		"the refusal never names -no-checksum, so it says a binary is required rather than that there is a way past. The line was: $ended"

	ok=1
	if printf '%s' "$ended" | grep_q -- "-compress" && printf '%s' "$ended" | grep_q -- "-netbuffer"; then ok=0; fi
	fo_check "$sc" "and that -no-checksum does not cover the bridge flags" "$ok" \
		"the refusal does not name both -compress and -netbuffer as refused on their own, so an operator finds that out by passing one and being refused again. The line was: $ended"

	ok=1
	if printf '%s' "$ended" | grep_q "unsupervised" && printf '%s' "$ended" | grep_q "unleased"; then ok=0; fi
	fo_check "$sc" "and what a helperless sync gives up" "$ok" \
		"the refusal does not name both the unsupervised target commands and the unleased run lock, so -no-checksum reads as free when it is the smaller of two costs. The line was: $ended"

	# --- 29b: and the way past actually works -------------------------------
	nobridge_sync "$sc" baseline -reinit -no-checksum -bridge-helper-path "$absent"
	if bench_sync_ok; then ok=0; else ok=1; fi
	fo_check "$sc" "-no-checksum syncs with no helper at all" "$ok" \
		"exit=$RUN_RC with -no-checksum and no helper -- which is the configuration the refusal above tells an operator to use, so a failure here makes that refusal a dead end. $(log_reason "$RUN_LOG")$(bench_sync_hint)"

	if [ "$ok" = 0 ]; then
		if grep_q 'starting full pull backup' "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "and really copied, rather than finding nothing to do" "$ok" \
			"no 'starting full pull backup' in $RUN_LOG after -reinit, so the run reported success without taking the full copy a reinit asks for"

		# ANNOUNCED, not silent, and this is the half that cannot be inferred
		# from behaviour. Both degradations are invisible in their
		# consequences -- a target command that wedges parks the run with no
		# symptom on this side, and an unleased lock looks exactly like a
		# leased one until this host dies -- so the log line is the only thing
		# that lets anyone tell afterwards which kind of run it was.
		if grep_q "UNSUPERVISED" "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "and says its target commands are unsupervised" "$ok" \
			"no UNSUPERVISED warning in $RUN_LOG, so a helperless run is indistinguishable afterwards from a supervised one"

		if grep_q "run lock is NOT leased" "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "and that its lock on the target is not leased" "$ok" \
			"no 'run lock is NOT leased' warning in $RUN_LOG -- the line docs/RUNBOOK.md calls the inventory of hosts where a disaster costs two hours"

		# --- 29c: the baseline is continuable -------------------------------
		#
		# A baseline nothing can extend is not a working sync, and exit 0 does
		# not tell the two apart: the checkpoint that makes the next run
		# incremental is written on the target by the same run that copies, so
		# a helperless run that copied and failed to record would look
		# identical here and diverge only on the run after.
		nobridge_sync "$sc" incremental -no-checksum -bridge-helper-path "$absent"
		if bench_sync_ok; then ok=0; else ok=1; fi
		fo_check "$sc" "a second helperless sync succeeds too" "$ok" \
			"exit=$RUN_RC on the second -no-checksum run against the same replica. $(log_reason "$RUN_LOG")$(bench_sync_hint)"

		if [ "$ok" = 0 ]; then
			if grep_q 'starting incremental pull backup' "$RUN_LOG"; then ok=0; else ok=1; fi
			fo_check "$sc" "and continues the chain rather than copying again" "$ok" \
				"the second helperless run was not incremental, so the first left no checkpoint the next could extend -- a helperless estate would re-copy every disk on every run while reporting success"
		fi
	fi

	# --- 29d: -no-checksum must not silence supervision ---------------------
	#
	# THE MIRROR, and the reason vmsync's helper probe runs on every path
	# instead of only when the check is on. Supervision has nothing to do with
	# checksums, so an estate passing -no-checksum for speed must still be told
	# its commands ARE supervised -- and the way that regresses is for
	# -no-checksum to skip the probe and report the absence of an answer as a
	# degradation, which would put the warning above on every run and make it
	# mean nothing.
	helper="$(bridge_helper_path)"
	if ! ssh_host_cmd "$TARGET_HOST" "test -x '$helper'" >/dev/null 2>&1; then
		log "   SKIP 29d: no executable $helper on $TARGET_HOST, so there is no supervised run to compare the helperless ones against. This rig IS the configuration 29a-c test."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP no bridge helper on target"
		return 0
	fi
	nobridge_sync "$sc" supervised -no-checksum
	if bench_sync_ok; then ok=0; else ok=1; fi
	fo_check "$sc" "-no-checksum with the helper present still syncs" "$ok" \
		"exit=$RUN_RC with -no-checksum and a usable helper at $helper. $(log_reason "$RUN_LOG")$(bench_sync_hint)"

	if [ "$ok" = 0 ]; then
		if grep_q "UNSUPERVISED" "$RUN_LOG"; then ok=1; else ok=0; fi
		fo_check "$sc" "and does not report itself unsupervised" "$ok" \
			"$RUN_LOG warns UNSUPERVISED on a target that has a usable helper, so -no-checksum has switched the helper probe off and every such run now reports a degradation it does not have"
	fi
}

# --- Stage 31: the source relay is still there for the verify ---------------
#
# A relay runs on the SOURCE host only when vmsync reaches that host over ssh
# and the transfer is bridged (-compress or -netbuffer). It ends itself once
# nothing has connected to it for its idle lease, fifteen minutes, and the
# verify needs it again after everything the target does with what was copied.
# On a large disk that takes longer than the lease. What keeps the relay there
# is vmsync's keepalive (cmd/vmsync/relaykeepalive.go), every 45 seconds.
#
# No bench disk makes that wait, so the stage has vmsync make it:
# -test=relay-gap starts the source relay with a short lease and then waits
# longer than that lease between the commit and the verify. The keepalive
# keeps its real period. A vmsync whose keepalive does not reach the relay
# fails the verify of the run with "connect source nbd ... server
# disconnected".
#
# Two runs, because the keepalive reaches the relay by a different road in
# each: straight to the source host's bridge port, and with -use-ssh through
# the ssh connection. The wait is one for the whole run, so on a domain with
# several disks every one of them is verified after it, and each is asked for
# by name.

# How this stage reaches the source: over ssh, set by stage_relay_keepalive
# and read by relay_gap_sync.
RELAY_SOURCE_URI=""

# relay_source_uri -- a libvirt URI that reaches the source over ssh, or
# nothing. SOURCE_SSH_URI from bench.conf, else SOURCE_URI when that is an ssh
# one already. A harness that runs on the source host reaches it without ssh
# (SOURCE_URI=qemu:///system), and vmsync then has no relay there at all.
relay_source_uri() {
	local uri="${SOURCE_SSH_URI:-$SOURCE_URI}"
	case "$uri" in
	*+ssh://*) printf '%s\n' "$uri" ;;
	esac
}

# relay_gap_sync SCENARIO PHASE [ARGS] -- one sync through a relay on the
# source, under the fault. The conf's own bridge flags are dropped
# (nobridge_sync) and -compress put back, because a relay needs a bridged
# transfer and ARGS decide about -use-ssh.
relay_gap_sync() {
	local scenario="$1" phase="$2"
	shift 2
	# vmsync_common_args reads SOURCE_URI when the command line is built, so
	# this local is what points the one run below at the ssh URI.
	local SOURCE_URI="$RELAY_SOURCE_URI"
	nobridge_sync "$scenario" "$phase" -compress -verify=fast -test=relay-gap "$@"
}

# relay_gap_checks SCENARIO VIA -- what the run relay_gap_sync just made has to
# show. VIA says which road the run took and leads every label, so the two
# runs' rows stay apart in the report.
relay_gap_checks() {
	local sc="$1" via="$2" ok dev label fault lease waited unverified=""
	local -a devs=()
	local l_ok="$via the sync and its verify succeed"
	local l_waited="$via the run waited longer than the relay's idle lease"
	local l_disks="$via every disk is verified after the wait"
	local l_alive="$via the relay answered every keepalive"

	# THE RIG, NOT VMSYNC. -use-ssh carries the bridge through ssh port
	# forwarding, and an sshd that refuses it (AllowTcpForwarding no, or
	# `restrict` / `no-port-forwarding` on the key) makes vmsync refuse the run
	# before anything is copied. No run can then say anything about the
	# keepalive on that road, so the four checks are recorded as not attempted,
	# under their own names, instead of failed.
	if ! bench_sync_ok && grep_q 'sync failed error=nbd bridge requires SSH port forwarding' "$RUN_LOG"; then
		warn "SKIP stage 31 $via: the sshd on the source host refuses ssh port forwarding, which -use-ssh needs, so vmsync refused the run. $(log_reason "$RUN_LOG")"
		for label in "$l_ok" "$l_waited" "$l_disks" "$l_alive"; do
			ungraded_row "$sc" "$label" "SKIP" "the sshd on the source host refuses ssh port forwarding; which -use-ssh needs"
		done
		return 0
	fi

	if bench_sync_ok; then ok=0; else ok=1; fi
	fo_check "$sc" "$l_ok" "$ok" \
		"exit=$RUN_RC. The run waited longer than the source relay's idle lease before its verify, so a verify that could not reach the source means the keepalive did not keep that relay in use. $(log_reason "$RUN_LOG")"

	# NOT VACUOUS: the run has to have waited, and for longer than the lease
	# it gave the relay. Both numbers are the run's own, read off the fault's
	# line, so this stage holds no copy of them that could fall out of step.
	fault="$(grep -m1 'TEST FAULT relay-gap' "$RUN_LOG" 2>/dev/null || true)"
	lease="$(printf '%s\n' "$fault" | sed -n 's/.* relay_idle_lease_seconds=\([0-9][0-9]*\).*/\1/p')"
	waited="$(printf '%s\n' "$fault" | sed -n 's/.* waiting_seconds=\([0-9][0-9]*\).*/\1/p')"
	ok=1
	if [ -n "$lease" ] && [ -n "$waited" ] && [ "$waited" -gt "$lease" ] \
		&& awk -v wall="$RUN_WALL_SECONDS" -v waited="$waited" 'BEGIN { exit !(wall >= waited) }'; then
		ok=0
	fi
	fo_check "$sc" "$l_waited" "$ok" \
		"the run took ${RUN_WALL_SECONDS}s and the fault's line in $RUN_LOG is: ${fault:-absent}. Without a wait longer than the lease the relay was never at risk, and the check above passed for nothing"

	# Every disk, by name: one verify line somewhere in the log would also be
	# there on a run that verified the first disk and lost the relay for the
	# second.
	mapfile -t devs < <(source_qcow_devs)
	for dev in ${devs[@]+"${devs[@]}"}; do
		grep -Eq "verify: images match.* disk=${dev}( |\$)" "$RUN_LOG" 2>/dev/null || unverified="$unverified $dev"
	done
	ok=1
	if [ ${#devs[@]} -gt 0 ] && [ -z "$unverified" ]; then ok=0; fi
	fo_check "$sc" "$l_disks" "$ok" \
		"$SOURCE_DOMAIN has ${#devs[@]} qcow2 disk(s) and $RUN_LOG has no 'verify: images match' for:${unverified:- (no disk could be listed; so none was asked for)}"

	# Only a run that waited had a relay to ask. On one that ended before its
	# wait, "no warning in the log" would pass a question nobody put.
	if [ -z "$fault" ]; then
		ungraded_row "$sc" "$l_alive" "SKIP" "the run ended before its wait; so there was no relay to ask"
		return 0
	fi
	if grep_q 'did not answer its keepalive' "$RUN_LOG"; then ok=1; else ok=0; fi
	fo_check "$sc" "$l_alive" "$ok" \
		"$RUN_LOG warns that the relay on the source did not answer its keepalive, on a rig where nothing should stop it from answering"
}

stage_relay_keepalive() {
	log "=== Stage 31: the source relay is still there for the verify ==="
	local sc=relay-keepalive ok helper reached=0

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" "$sc" dryrun DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi
	RELAY_SOURCE_URI="$(relay_source_uri)"
	if [ -z "$RELAY_SOURCE_URI" ]; then
		warn "SKIP stage 31: needs a libvirt URI that reaches the source over ssh, because only then does vmsync run a relay on the source host. SOURCE_URI in $CONF is '$SOURCE_URI' and SOURCE_SSH_URI is '${SOURCE_SSH_URI:-unset}'. Set SOURCE_SSH_URI to the same libvirt over ssh, for example qemu+ssh://USER@${SOURCE_HOST:-source-host}/system -- on a harness that runs on the source host, that is an ssh connection to the host itself."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP no ssh URI for the source (SOURCE_SSH_URI)"
		return 0
	fi
	if [ -z "${SOURCE_HOST:-}" ]; then
		warn "SKIP stage 31: needs SOURCE_HOST in $CONF -- it asks the source host, over ssh, whether vmsync-bridge-helper is there."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP SOURCE_HOST unset"
		return 0
	fi

	# THIS MACHINE HAS TO REACH THE SOURCE HOST OVER SSH, and on a harness that
	# runs on the source host that means reaching itself. Two things open that
	# connection. libvirt does, for the qemu+ssh URI, through the system ssh
	# client and as the user in the URI. vmsync does, with the conf's SSH_USER
	# and SSH_KEY, which is also what ssh_host_cmd connects with. Both are
	# asked here: a run that cannot connect fails every check below, for a
	# reason the keepalive has no part in.
	if ! domain_exists "$RELAY_SOURCE_URI" "$SOURCE_DOMAIN"; then
		warn "SKIP stage 31: libvirt cannot reach $SOURCE_DOMAIN by $RELAY_SOURCE_URI: $(printf '%s' "$VIRSH_ERR" | tr -s '[:space:]' ' '). This machine has to reach the source host over ssh without a prompt, as the user in that URI -- itself, when it is the source host. README.md, stage 31, says what has to be in place."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP libvirt cannot reach the source over ssh"
		return 0
	fi
	# Over ssh even when the source is this machine, since that connection is
	# half of what is being asked. 255 is ssh's own status for a connection it
	# could not make; any other is the answer of the test on the far side.
	helper="$(bridge_helper_path)"
	ssh_host_cmd "$SOURCE_HOST" "test -x '$helper'" </dev/null >/dev/null 2>&1 || reached=$?
	if [ "$reached" = 255 ]; then
		warn "SKIP stage 31: ssh to the source host $SOURCE_HOST does not work with the SSH_USER and SSH_KEY of $CONF, and vmsync opens that same connection. This machine has to reach the source host over ssh without a prompt -- itself, when it is the source host. README.md, stage 31, says what has to be in place."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP ssh to the source host does not work"
		return 0
	fi
	if [ "$reached" != 0 ]; then
		warn "SKIP stage 31: no executable $helper on the source host $SOURCE_HOST. The relay on the source is that binary, so this rig has no relay to keep alive."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP no bridge helper on source"
		return 0
	fi
	stage_needs_target_shutoff "$CSV" "$sc" "stage relay-keepalive" || return 0

	# --- 31a: the keepalive goes straight to the source's bridge port -------
	relay_gap_sync "$sc" direct

	# VMSYNC'S OWN WORD ON THE SSH REQUIREMENT, and the only one that settles
	# it. The ssh above went through the system ssh client, which goes on to
	# the account's other keys when the one it was given is refused. vmsync
	# offers the conf's SSH_KEY, and what an ssh-agent holds, and nothing
	# else: a host that `ssh` logs in to can still refuse it. That is the rig
	# and not the keepalive, and no later run could go differently.
	if ! bench_sync_ok && grep_q 'sync failed error=connect ssh for source' "$RUN_LOG"; then
		warn "SKIP stage 31: vmsync could not log in to the source host over ssh. It offers the SSH_KEY of $CONF (${SSH_KEY:-unset}) and no other key of this account, so the ssh command getting through from this machine does not show that vmsync will. The public half of that key has to be in authorized_keys on the source host. README.md, stage 31, has the command that checks it. $(log_reason "$RUN_LOG")"
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP vmsync cannot log in to the source host over ssh"
		return 0
	fi
	relay_gap_checks "$sc" "without -use-ssh"

	# --- 31b: and through the ssh connection --------------------------------
	relay_gap_sync "$sc" use-ssh -use-ssh
	relay_gap_checks "$sc" "with -use-ssh"

	# --- 31c: the pair goes back to its usual source URI --------------------
	#
	# The two runs above recorded the host of the ssh URI as the replica's
	# source, which is not always the name the conf's own URI records. An
	# ordinary sync writes the usual one back for the stages after this, and
	# has to find a chain it can continue.
	bench_sync "$sc" usual-source
	if bench_sync_ok && grep_q 'starting incremental pull backup' "$RUN_LOG"; then ok=0; else ok=1; fi
	fo_check "$sc" "an ordinary sync from the usual source URI continues the chain" "$ok" \
		"exit=$RUN_RC, and it is incremental only if $RUN_LOG says 'starting incremental pull backup'. The two runs under the fault each left a checkpoint this one should extend. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
}

# --- Stage 32: a guest is frozen for the start of its backup, and no longer --
#
# THE CLAIM: vmsync keeps a guest frozen for one thing, the start of the backup
# job that fixes what the copy reads, and gives the guest back the moment that
# is over -- started, refused, or still not there when -freeze-timeout (three
# seconds, counted from the moment the freeze is asked for) has passed.
#
# WHETHER THE COPY IS THE FROZEN DISK CANNOT BE SEEN FROM HERE. The order that
# gets it right and the order that gets it wrong differ by what a guest writes
# within a few milliseconds, and no harness can place a write there. vmsync's
# own tests pin that order. What a harness can see is what the guest and the
# source are left with, which is also what goes wrong where it hurts: a guest
# still frozen after a start that failed, or a checkpoint and a backup job left
# on the source by a start libvirt accepted and vmsync gave up on.
#
# Six faults, since nothing outside the process can make libvirt accept a
# start and vmsync see it fail (libvirtsync.TestFaultFailBackupStart), nor
# choose the moment a freeze answers or a log stops being read.
#
#   32a  -test=stall-after-backup-start holds the run still right after the
#        start. The source must show, right then, a backup job carrying this
#        run's mark for a checkpoint this run made, and the guest thawed.
#   32b  -test=fail-backup-start reports as refused a start libvirt accepted.
#        The guest is thawed before anything is cleaned up, the job and the
#        checkpoint are gone, and the next sync is incremental.
#   32c  -test=slow-backup-start keeps that start from returning. The guest is
#        thawed at the limit, and the rest as in 32b. It needs a guest that
#        can be frozen, so one with an agent.
#   32d  -test=slow-freeze makes the freeze itself slower than the limit, here
#        -freeze-timeout 1. The run ends at the limit without starting a
#        backup, the guest is thawed as soon as its freeze answers, and the
#        rest as in 32b.
#   32e  -test=late-freeze-answer freezes the guest and keeps the answer back
#        until the run has stopped waiting for it. vmsync cannot thaw a guest
#        whose freeze it has not heard of, so it leaves a thaw with libvirt,
#        and that thaw is what gives the guest back. The rest as in 32b.
#   32f  -test=stalled-log keeps the run's log from taking anything for six
#        seconds from the moment the guest is frozen. A line written between
#        the freeze and the thaw would keep the guest frozen that long, so the
#        guest must be thawed within a second all the same, and the run
#        complete.
#   32g  the libvirt daemon closes the run's connection to the source while
#        -test=slow-backup-start holds the guest frozen, which is what a
#        restart of the daemon does to a run. A thaw asked on that connection
#        fails for good, so vmsync has to ask again on a new one, and the
#        guest's own agent is asked whether it took. It needs virt-admin and a
#        source on this machine.
#
# vmsync writes nothing to its log from the freeze to the thaw (32f is why), so
# what tells that a guest was frozen and thawed is the one line it writes once
# the thaw has answered, which also says how long it kept the guest.

# frozen_start_watch LOG OUT -- wait for the run writing LOG to say it stands
# still after its backup start, then write to OUT what the source shows right
# then. Runs in the background beside the sync it watches; the stage ends it.
frozen_start_watch() {
	local log_file="$1" out="$2" i=0
	while [ $i -lt 1200 ]; do
		if grep -q 'TEST FAULT stall-after-backup-start' "$log_file" 2>/dev/null; then
			{
				printf 'job=%s\n' "$(source_job_export)"
				printf 'newest=%s\n' "$(source_own_checkpoints | tail -1)"
			} >"$out"
			return 0
		fi
		sleep 0.5
		i=$((i + 1))
	done
	return 0
}

# frozen_start_thawed_before LOG MARKER -- whether the run froze its guest and
# says it thawed again before the first line holding MARKER.
#   0  it does    1  it thawed later, or never    2  the guest was never frozen
frozen_start_thawed_before() {
	local log_file="$1" marker="$2" thaw_at mark_at
	[ -r "$log_file" ] || return 2
	! grep -q 'Filesystem freeze failed' "$log_file" || return 2
	thaw_at="$(grep -n -m1 'source filesystems were frozen and are thawed again' "$log_file" 2>/dev/null | cut -d: -f1)"
	mark_at="$(grep -n -m1 -- "$marker" "$log_file" 2>/dev/null | cut -d: -f1)"
	[ -n "$thaw_at" ] && [ -n "$mark_at" ] && [ "$thaw_at" -lt "$mark_at" ]
}

# frozen_start_kept_ms LOG -- how long the run kept its guest, as it says once
# the guest is thawed: from the freeze being asked for to the thaw being asked
# for, in milliseconds. Nothing when the run does not say.
frozen_start_kept_ms() {
	sed -n 's/.*source filesystems were frozen and are thawed again freeze_to_thaw_ms=\([0-9][0-9]*\) .*/\1/p' "$1" 2>/dev/null | head -1
}

# frozen_start_seconds_frozen LOG FROM TO -- how long the guest stayed frozen,
# by the clock of the log's own lines: from the line holding FROM to the line
# holding TO. A line carries the moment vmsync asked for it to be written, also
# when it got through later. Nothing when either line is missing.
frozen_start_seconds_frozen() {
	local log_file="$1" froze thawed
	froze="$(grep -m1 -- "$2" "$log_file" 2>/dev/null | cut -c1-19)"
	thawed="$(grep -m1 -- "$3" "$log_file" 2>/dev/null | cut -c1-19)"
	[ -n "$froze" ] && [ -n "$thawed" ] || return 0
	printf '%s' "$(($(date -d "$thawed" +%s) - $(date -d "$froze" +%s)))"
}

# frozen_start_left_clean SCENARIO BEFORE PHASE -- what a failed start must leave
# on the source, and the sync after it. BEFORE is vmsync's checkpoints as they
# were before the failing run, PHASE the name its checks are filed under.
frozen_start_left_clean() {
	local sc="$1" before="$2" phase="$3" ok job after
	job="$(source_job_export)"
	after="$(source_own_checkpoints | tr '\n' ' ')"
	if [ -z "$job" ] && [ "$after" = "$before" ]; then ok=0; else ok=1; fi
	fo_check "$sc" "$phase: no backup job and no checkpoint of that run are left on the source" "$ok" \
		"the source shows backup job '${job:-none}' and vmsync checkpoints '$after', want no job and '$before'. libvirt had made both before the start was given up on, so both are this run's to remove: left there, the job blocks every backup of $SOURCE_DOMAIN and the checkpoint is one the replica never received"
	bench_sync "$sc" "after-$phase" -verify=fast
	if bench_sync_ok && grep_q 'starting incremental pull backup' "$RUN_LOG"; then ok=0; else ok=1; fi
	fo_check "$sc" "$phase: the next sync is incremental and verifies" "$ok" \
		"exit=$RUN_RC, and it is incremental only if $RUN_LOG says 'starting incremental pull backup'. A start that failed must cost the pair nothing. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
}

# frozen_start_admin_uri -- the libvirt daemon behind SOURCE_URI as virt-admin
# names it, when that daemon runs on this machine and virt-admin reaches it.
# Nothing otherwise.
#
# A libvirt of separate daemons answers as virtqemud and one of a single daemon
# as libvirtd, and each has one server, named after itself.
frozen_start_admin_uri() {
	local mode daemon
	case "$SOURCE_URI" in
	qemu:///system) mode=system ;;
	qemu:///session) mode=session ;;
	*) return 0 ;;
	esac
	for daemon in virtqemud libvirtd; do
		if LC_ALL=C virt-admin -c "$daemon:///$mode" client-list "$daemon" >/dev/null 2>&1; then
			printf '%s:///%s' "$daemon" "$mode"
			return 0
		fi
	done
}

# frozen_start_close_connection LOG ADMIN_URI OUT -- wait for the run writing
# LOG to say its guest is frozen behind a start that does not return, then have
# the libvirt daemon at ADMIN_URI close that run's connection, and write to OUT
# how many connections were closed. Runs in the background beside the sync it
# watches; the stage ends it.
#
# The run is the client whose process was started with -test=slow-backup-start:
# a connection through a local socket carries the process id of whoever opened
# it. A client that came another way carries none and matches nothing. No
# other client is touched.
frozen_start_close_connection() {
	local log_file="$1" admin="$2" out="$3" i=0 server id pid closed=0
	server="${admin%%:*}"
	while [ $i -lt 6000 ]; do
		if grep -q 'TEST FAULT slow-backup-start' "$log_file" 2>/dev/null; then
			for id in $(LC_ALL=C virt-admin -c "$admin" client-list "$server" 2>/dev/null | awk '$1 ~ /^[0-9]+$/ { print $1 }'); do
				pid="$(LC_ALL=C virt-admin -c "$admin" client-info "$server" "$id" 2>/dev/null | sed -n 's/^unix_process_id *: *//p' || true)"
				tr '\0' ' ' 2>/dev/null <"/proc/$pid/cmdline" | grep_q -- ' -test=slow-backup-start ' || continue
				if LC_ALL=C virt-admin -c "$admin" client-disconnect "$server" "$id" >/dev/null 2>&1; then
					closed=$((closed + 1))
				fi
			done
			printf 'closed=%s\n' "$closed" >"$out"
			return 0
		fi
		sleep 0.1
		i=$((i + 1))
	done
	return 0
}

# frozen_start_guest_state -- what the guest's own agent says of its
# filesystems: frozen or thawed. Nothing when the agent does not answer.
frozen_start_guest_state() {
	virsh_uri "$SOURCE_URI" qemu-agent-command "$SOURCE_DOMAIN" '{"execute":"guest-fsfreeze-status"}' 2>/dev/null |
		sed -n 's/.*"return" *: *"\([a-z]*\)".*/\1/p' | head -1 || true
}

stage_frozen_start() {
	log "=== Stage 32: a guest is frozen for the start of its backup, and no longer ==="
	local sc=frozen-start ok rc before job newest want watch out frozen_for kept admin closed state

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" "$sc" dryrun DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi
	if [ -z "${TAMPER_DISK_DEV:-}" ]; then
		warn "SKIP stage 32: needs TAMPER_DISK_DEV in $CONF -- it names the disk whose export tells whose backup job is running on the source."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP TAMPER_DISK_DEV unset"
		return 0
	fi
	if [ "$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)" != running ]; then
		warn "SKIP stage 32: $SOURCE_DOMAIN is not running, and only a running guest is frozen."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP source not running"
		return 0
	fi
	stage_needs_target_shutoff "$CSV" "$sc" "stage frozen-start" || return 0
	if virsh_uri "$SOURCE_URI" backup-dumpxml "$SOURCE_DOMAIN" >/dev/null 2>&1; then
		warn "SKIP stage 32: a backup job is already running on $SOURCE_DOMAIN. It may be a real one, so this stage does not touch it."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP a backup job is already running"
		return 0
	fi

	# The stage needs a pair whose syncs succeed, or a failure below would be
	# anybody's.
	bench_sync "$sc" baseline
	if ! bench_sync_ok; then
		warn "SKIP stage 32: the baseline sync failed, so a failure below would prove nothing. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP baseline sync failed"
		return 0
	fi

	# --- 32a: what the source shows when the guest is given back ------------
	before="$(source_own_checkpoints | tr '\n' ' ')"
	out="$RUN_DIR/frozen-start.watch"
	rm -f "$out"
	frozen_start_watch "$RUN_DIR/logs/$sc.given-back.log" "$out" &
	watch=$!
	bench_sync "$sc" given-back -test=stall-after-backup-start -verify=fast
	kill "$watch" 2>/dev/null || true
	wait "$watch" 2>/dev/null || true
	if grep_q 'unknown -test fault' "$RUN_LOG"; then
		fo_check "$sc" "a run can be held still right after its backup start" 1 \
			"this vmsync does not know -test=stall-after-backup-start, so nothing in this stage can be staged with it. $(log_reason "$RUN_LOG")"
		return 0
	fi
	if bench_sync_ok && grep_q 'TEST FAULT stall-after-backup-start' "$RUN_LOG"; then ok=0; else ok=1; fi
	fo_check "$sc" "a run held still right after its backup start completes and verifies" "$ok" \
		"exit=$RUN_RC, and the fault took only if $RUN_LOG says 'TEST FAULT stall-after-backup-start'. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
	job="$(sed -n 's/^job=//p' "$out" 2>/dev/null || true)"
	newest="$(sed -n 's/^newest=//p' "$out" 2>/dev/null || true)"
	# uname -n is what vmsync marks its own jobs with, on the machine it runs on.
	want="vmsync-$(uname -n)-$newest-$TAMPER_DISK_DEV"
	ok=1
	case " $before" in
	*" $newest "*) ;; # the newest checkpoint was there before this run: it made none
	*) if [ "$job" = "$want" ]; then ok=0; fi ;;
	esac
	fo_check "$sc" "when the guest is given back its backup job is running, for a checkpoint this run made" "$ok" \
		"while the run stood still the source showed backup job '${job:-none}' and newest vmsync checkpoint '${newest:-none}'. Want the job '$want', for a checkpoint that was not among '$before'. The job is what fixes the disk the copy reads: a guest given back before it runs writes into this run's copy"
	rc=0
	frozen_start_thawed_before "$RUN_LOG" 'TEST FAULT stall-after-backup-start' || rc=$?
	if [ "$rc" = 2 ]; then
		ungraded_row "$sc" "and the guest is thawed by then" N/A "the guest could not be frozen, so there was nothing to thaw. $(grep -m1 'Filesystem freeze failed' "$RUN_LOG" 2>/dev/null | sed 's/.*error=//' | tr ',' ';' | cut -c1-160)"
	else
		fo_check "$sc" "and the guest is thawed by then" "$rc" \
			"$RUN_LOG does not say the guest is thawed ('source filesystems were frozen and are thawed again') before it says the run stands still, so the guest stayed frozen past the start of its backup"
	fi

	# --- 32b: a start libvirt accepted, reported as refused -----------------
	before="$(source_own_checkpoints | tr '\n' ' ')"
	bench_sync "$sc" refused -test=fail-backup-start
	if [ "$RUN_RC" != 0 ] && grep_q 'TEST FAULT fail-backup-start' "$RUN_LOG"; then ok=0; else ok=1; fi
	fo_check "$sc" "refused: a start reported as refused fails the run" "$ok" \
		"exit=$RUN_RC, want a failure whose log says 'TEST FAULT fail-backup-start'. $(log_reason "$RUN_LOG")"
	rc=0
	frozen_start_thawed_before "$RUN_LOG" 'stopping libvirt backup job' || rc=$?
	if [ "$rc" = 2 ]; then
		ungraded_row "$sc" "refused: the guest is thawed before anything is cleaned up" N/A "the guest could not be frozen, so there was nothing to thaw"
	else
		fo_check "$sc" "refused: the guest is thawed before anything is cleaned up" "$rc" \
			"$RUN_LOG does not say the guest is thawed before 'stopping libvirt backup job', so the guest waited frozen on the cleanup of a start that had already failed"
	fi
	frozen_start_left_clean "$sc" "$before" refused

	# --- 32c: a start that does not return ----------------------------------
	before="$(source_own_checkpoints | tr '\n' ' ')"
	bench_sync "$sc" slow -test=slow-backup-start
	if grep_q 'needs a guest that could be frozen' "$RUN_LOG"; then
		ungraded_row "$sc" "slow: a start that does not return is given up on and the guest thawed" N/A "the guest could not be frozen, and the limit protects a frozen guest and no other"
	else
		if [ "$RUN_RC" != 0 ] && grep_q 'backup job had not started 3s after the freeze was asked for' "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "slow: a start that does not return is given up on" "$ok" \
			"exit=$RUN_RC, want a failure whose log says the 'backup job had not started 3s after the freeze was asked for'. $(log_reason "$RUN_LOG")"
		kept="$(frozen_start_kept_ms "$RUN_LOG")"
		# Three seconds, and one more for a host too busy to thaw on the dot.
		if [ -n "$kept" ] && [ "$kept" -le 4000 ]; then ok=0; else ok=1; fi
		fo_check "$sc" "slow: the guest is thawed within three seconds of its freeze being asked for" "$ok" \
			"the thaw was asked for ${kept:-an unknown number of} ms after the freeze, as $RUN_LOG says once the guest is thawed ('freeze_to_thaw_ms'). Want 3000, and 4000 at most"
	fi
	frozen_start_left_clean "$sc" "$before" slow

	# --- 32d: a freeze slower than -freeze-timeout ---------------------------
	#
	# The limit is counted from the moment the freeze is asked for, so a freeze
	# that has not taken by then ends the run before any backup is started. One
	# second here, which also shows that the option is what sets the limit.
	before="$(source_own_checkpoints | tr '\n' ' ')"
	bench_sync "$sc" slow-freeze -test=slow-freeze -freeze-timeout 1
	if [ "$RUN_RC" != 0 ] && grep_q 'were still not frozen 1s after the freeze was asked for' "$RUN_LOG"; then ok=0; else ok=1; fi
	fo_check "$sc" "slow-freeze: a freeze that has not taken by -freeze-timeout ends the run" "$ok" \
		"exit=$RUN_RC, want a failure whose log says the guest's filesystems 'were still not frozen 1s after the freeze was asked for'. $(log_reason "$RUN_LOG")"
	if grep_q 'source nbd port in use' "$RUN_LOG"; then ok=1; else ok=0; fi
	fo_check "$sc" "slow-freeze: no backup job is started for a guest whose freeze is still out" "$ok" \
		"$RUN_LOG says 'source nbd port in use', so a backup job was started although the run had given up on the freeze: that copy would not be the frozen disk"
	if grep_q 'Filesystem freeze failed' "$RUN_LOG"; then
		ungraded_row "$sc" "slow-freeze: the guest is thawed as soon as its late freeze answers" N/A "the guest could not be frozen, so there was nothing to thaw"
	else
		kept="$(frozen_start_kept_ms "$RUN_LOG")"
		# The fault holds the freeze back for two seconds, twice the limit, and
		# the thaw has to follow the freeze's answer at once: one second more.
		if [ -n "$kept" ] && [ "$kept" -le 3000 ]; then ok=0; else ok=1; fi
		fo_check "$sc" "slow-freeze: the guest is thawed as soon as its late freeze answers" "$ok" \
			"the thaw was asked for ${kept:-an unknown number of} ms after the freeze, as $RUN_LOG says once the guest is thawed ('freeze_to_thaw_ms'). The fault holds the freeze back for 2000 of them, so want 3000 at most. A freeze that takes after the run gave up has nobody else to thaw it"
	fi
	frozen_start_left_clean "$sc" "$before" slow-freeze

	# --- 32e: a freeze whose answer comes after the run stopped waiting ------
	#
	# A freeze that is still out when vmsync leaves cannot be thawed by vmsync.
	# What it does is leave a thaw with libvirt, which keeps it behind the
	# freeze and runs it when the freeze lands. Under the fault the guest is
	# frozen and the answer kept back, so the thaw vmsync leaves runs at once:
	# that shows vmsync asks for it. That libvirt keeps such a thaw for thirty
	# seconds, and runs it for a client that has gone, is libvirt's own doing
	# and cannot be shown from here.
	before="$(source_own_checkpoints | tr '\n' ' ')"
	bench_sync "$sc" late-answer -test=late-freeze-answer -freeze-timeout 1
	if ! grep_q 'TEST FAULT late-freeze-answer' "$RUN_LOG"; then
		# The fault does nothing for a guest that could not be frozen, and the
		# run was an ordinary sync.
		ungraded_row "$sc" "late-answer: a thaw is left with libvirt for a freeze that has not answered" N/A "the guest could not be frozen, so no freeze was out"
	else
		if [ "$RUN_RC" != 0 ] && grep_q "thaw queued behind the guest's freeze has run" "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "late-answer: a thaw is left with libvirt for a freeze that has not answered" "$ok" \
			"exit=$RUN_RC, want a failure whose log says the 'thaw queued behind the guest's freeze has run'. Without that thaw nobody gives the guest back once vmsync has gone. $(log_reason "$RUN_LOG")"
		frozen_for="$(frozen_start_seconds_frozen "$RUN_LOG" 'TEST FAULT late-freeze-answer' "thaw queued behind the guest's freeze has run")"
		# One second of -freeze-timeout, two of waiting for the answer, and one
		# more because the log's clock has whole seconds.
		if [ -n "$frozen_for" ] && [ "$frozen_for" -le 4 ]; then ok=0; else ok=1; fi
		fo_check "$sc" "late-answer: that thaw gives the guest back within four seconds of its freeze" "$ok" \
			"frozen for ${frozen_for:-an unknown number of} seconds by the clock of $RUN_LOG's own lines, from 'TEST FAULT late-freeze-answer' to 'thaw queued behind the guest's freeze has run'. Want 3, read as 4 at most"
		frozen_start_left_clean "$sc" "$before" late-answer
	fi

	# --- 32f: a log that takes nothing while the guest is frozen -------------
	#
	# vmsync writes its log as it goes, and a write waits for as long as
	# whatever reads the log does not read: a full pipe, a paused terminal, a
	# disk that does not answer. A line written between the freeze and the thaw
	# would keep the guest frozen for that long, so vmsync writes none there.
	# Under the fault its log takes nothing for six seconds from the moment the
	# guest is frozen, and the guest has to be given back at once all the same.
	# The line that says so is the clock: it carries the moment vmsync asked
	# for it to be written, which is right after the thaw answered.
	bench_sync "$sc" stalled-log -test=stalled-log -verify=fast
	if grep_q 'unknown -test fault' "$RUN_LOG"; then
		fo_check "$sc" "stalled-log: a run can have its log stalled while its guest is frozen" 1 \
			"this vmsync does not know -test=stalled-log, so whether it writes to its log with a guest frozen cannot be shown. $(log_reason "$RUN_LOG")"
	elif grep_q 'Filesystem freeze failed' "$RUN_LOG"; then
		ungraded_row "$sc" "stalled-log: the guest is thawed within a second, while its log takes nothing" N/A "the guest could not be frozen, so no line could keep it frozen"
	else
		if bench_sync_ok && grep_q 'TEST FAULT stalled-log' "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "stalled-log: a run whose log takes nothing while its guest is frozen completes and verifies" "$ok" \
			"exit=$RUN_RC, and the fault took only if $RUN_LOG says 'TEST FAULT stalled-log'. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
		frozen_for="$(frozen_start_seconds_frozen "$RUN_LOG" 'TEST FAULT stalled-log' 'source filesystems were frozen and are thawed again')"
		# The start of a backup job takes a fraction of a second: one second,
		# since the log's clock has whole seconds.
		if [ -n "$frozen_for" ] && [ "$frozen_for" -le 1 ]; then ok=0; else ok=1; fi
		fo_check "$sc" "stalled-log: the guest is thawed within a second, while its log takes nothing" "$ok" \
			"thawed ${frozen_for:-an unknown number of} seconds after its freeze by the clock of $RUN_LOG's own lines, from 'TEST FAULT stalled-log' to 'source filesystems were frozen and are thawed again'. The log took nothing for six seconds from the first of them: a line vmsync writes between the freeze and the thaw keeps the guest frozen for as long"
	fi

	# --- 32g: the run's connection to the source closes with the guest frozen -
	#
	# vmsync thaws the guest over the connection it opened to the source, and a
	# closed connection does not come back: every thaw asked on it fails. What
	# closes it is a restart of the libvirt daemon. The bench cannot restart
	# the daemon of a hypervisor that is in use, so it has the daemon close
	# this one connection (virt-admin client-disconnect), which the run cannot
	# tell from a restart. The start is kept from returning as in 32c, which
	# holds the guest frozen until the freeze timeout thaws it, and the
	# connection is closed meanwhile. The thaw then has to be asked again on a
	# new connection, and the guest's own agent is asked whether it took.
	admin="$(frozen_start_admin_uri)"
	if [ -z "$admin" ]; then
		ungraded_row "$sc" "closed-connection: a guest whose run lost its connection to the source is not left frozen" N/A "virt-admin reaches no libvirt daemon on this machine for $SOURCE_URI, so the run's connection cannot be closed from here"
	else
		before="$(source_own_checkpoints | tr '\n' ' ')"
		out="$RUN_DIR/frozen-start.closed"
		frozen_start_close_connection "$RUN_DIR/logs/$sc.closed-connection.log" "$admin" "$out" &
		watch=$!
		bench_sync "$sc" closed-connection -test=slow-backup-start
		kill "$watch" 2>/dev/null || true
		wait "$watch" 2>/dev/null || true
		closed="$(sed -n 's/^closed=//p' "$out" 2>/dev/null || true)"
		state="$(frozen_start_guest_state)"
		# A guest that is not thawed is graded whatever else happened: nothing
		# excuses a run that leaves its guest frozen.
		if grep_q 'needs a guest that could be frozen' "$RUN_LOG"; then
			ungraded_row "$sc" "closed-connection: a guest whose run lost its connection to the source is not left frozen" N/A "the guest could not be frozen, so there was nothing to thaw"
		elif [ "$state" = thawed ] && [ "${closed:-0}" = 0 ]; then
			ungraded_row "$sc" "closed-connection: a guest whose run lost its connection to the source is not left frozen" N/A "the run was not found among the clients of $admin, or the daemon would not close its connection, so nothing was shown"
		elif [ "$state" = thawed ] && ! grep_q 'filesystem thaw' "$RUN_LOG"; then
			# No thaw failed: the guest had been thawed before the connection closed.
			ungraded_row "$sc" "closed-connection: a guest whose run lost its connection to the source is not left frozen" N/A "the connection was closed after the guest had been thawed over it, so nothing was shown: $RUN_LOG tells of no thaw that failed"
		else
			if [ "$state" = thawed ]; then ok=0; else ok=1; fi
			fo_check "$sc" "closed-connection: a guest whose run lost its connection to the source is not left frozen" "$ok" \
				"after the run the guest's agent says its filesystems are '${state:-nothing, it does not answer}', want 'thawed'. The daemon closed the run's connection while the guest was frozen, and a thaw asked on a closed connection fails however often it is asked: it has to be asked on a new one. $(log_reason "$RUN_LOG")"
			if grep_q 'thawed the source filesystems on a new connection' "$RUN_LOG" && ! grep_q 'still FROZEN' "$RUN_LOG"; then ok=0; else ok=1; fi
			fo_check "$sc" "closed-connection: the run says it thawed the guest on a new connection" "$ok" \
				"want $RUN_LOG to say 'thawed the source filesystems on a new connection', and not that the guest is 'still FROZEN'. A run that thaws its guest and reports it frozen sends somebody to a guest that is fine. $(log_reason "$RUN_LOG")"
		fi
		# The stage does not leave a guest frozen behind it either.
		if [ "$state" = frozen ]; then
			warn "stage 32: $SOURCE_DOMAIN was left with its filesystems frozen; thawing it"
			virsh_uri "$SOURCE_URI" domfsthaw "$SOURCE_DOMAIN" >/dev/null 2>&1 || true
		fi
		frozen_start_left_clean "$sc" "$before" closed-connection
	fi
}

# --- Stage 33: a stop signal ends a run through its cleanup -----------------
#
# THE CLAIM: a sync that is told to stop gives the source back before it ends,
# however often it is told. The first stop signal starts its cleanup; a second,
# a third and a fourth are logged and change nothing; the fifth ends the
# process at once. A run stopped at the very end of its copy leaves a pair the
# next sync can use, and one stopped while libvirt is starting its backup job
# leaves no job behind. A run that is ended with no cleanup at all while it
# commits has written on the replica what it was about to do, and has left
# beside the disks the delta files it was committing. The next sync finishes
# that commit from them before it copies anything. Without them it refuses,
# and a rebuild repairs the replica. A rebuild finishes nothing: the delta
# files beside a disk go the way that disk goes, removed with it or set aside
# under its name.
#
# TWO SIGNALS ARE WHAT A SUPERVISOR SENDS. systemd signals every process of
# vmsync-agent's unit, and the agent signals each vmsync it started on top of
# that. A cleanup that ended at the second one would leave a guest frozen, a
# source suspended for -verify paused, and the backup job open.
#
# The signals go to the vmsync this stage has just started: the process whose
# command line names that run's own metrics file. They are sent by a watcher
# that waits for a line of that run's log, so the log of a phase that is tried
# more than once is removed before each try: a line left there by the try
# before would have the watcher signal the next run before it has said anything.
#
#   33a  two SIGTERMs while -test=stall-after-backup-start holds the run still
#        with its backup job open. The run ends through its cleanup and says
#        which signal would have ended it, no backup job and no checkpoint of
#        that run stay on the source, and the next sync is incremental.
#   33b  two SIGTERMs while -test=slow-backup-start holds the guest frozen
#        behind a start that does not return. The guest's own agent says it is
#        thawed after the run, and the rest as in 33a. It needs a guest that
#        can be frozen, so one with an agent.
#   33c  five SIGTERMs in the hold of 33a. The run says that the fifth ends it.
#        What it left on the source is the next sync's to remove, and that sync
#        is incremental.
#   33d  one SIGTERM when the last disk of an ordinary sync is complete. The
#        cleanup removes that run's checkpoint from the source while the run
#        is on its last steps, so the run must not record it on the replica:
#        the replica keeps the checkpoint it had, and the next sync is
#        incremental.
#   33e  two SIGTERMs when an ordinary sync says that it is starting its
#        backup, which is a moment before it asks libvirt for the job. libvirt
#        shows no job to stop until it has made one, and the cleanup looks for
#        it once: so the run must not start a job it was told to stop before,
#        and must wait for the answer of a start that is out. No backup job
#        and no checkpoint of that run stay on the source.
#   33f  SIGKILL when an ordinary sync says that it commits. No cleanup answers
#        that, and the commit goes on without the run, so a disk of the replica
#        ends up newer than any time on record for it. Before its first commit
#        the run wrote on the replica which disks it was about to commit, and
#        it left its delta files beside them. So the next sync does not take
#        that disk for one somebody else wrote: before it copies anything it
#        finishes that commit, by committing those delta files again, and
#        takes the record and the files away. The replica compares equal to
#        its source after it.
#   33g  between that kill and that next sync, a sync started while a disk the
#        record names is still open for writing. It stands down, with the exit
#        of a run that found a lock held, and leaves the record, the recorded
#        times and the files on the target as they were. The writer is a
#        qemu-nbd this stage starts on the target, since a commit on real
#        storage ends too soon to start a sync beside it.
#   33h  a second run killed in its commit, and its delta files removed from
#        the target by hand. Nothing on the target can finish that commit any
#        more, so the next sync refuses, leaves the replica as it is, and says
#        that a rebuild repairs it. It must not copy: a delta file of its own
#        beside a record that is still there is one the sync after it would
#        commit as if it finished that commit. The rebuild then repairs the
#        replica. It is made to delete the disks it replaces, and it has to
#        remove a file this stage leaves beside a disk under the name of a
#        delta file, since no later sync would name it again.
#   33i  a rebuild that sets the disks aside, with such a file beside one of
#        them. The file has to go where its disk goes: under the name the disk
#        is set aside with, followed by what followed the disk's name in its
#        own. A delta file is what completes a disk whose commit did not end,
#        so a rebuild that keeps the disk keeps it, and under that name no
#        promotion takes it for a delta file of the new disk. The sync after
#        it is incremental. This phase kills nothing, and is made whether or
#        not the kills of 33f and 33h landed.
#
# 33c, 33d, 33e, 33f and 33h depend on when a signal lands. 33c is graded when
# the fifth signal reached the run before it had ended, 33d when the cleanup
# did remove the checkpoint, 33e when the run was told to stop before the start
# of its backup job had answered, and 33f and 33h when the kill left a disk of
# the replica newer than the time on record for it. Each is tried up to three
# times, and recorded as N/A when it never came to that. 33g is staged on what
# 33f left, and is N/A with it.

# stop_signal_run_pid PROM -- the process id of the vmsync whose command line
# names the metrics file PROM, which is the run a phase of this stage has just
# started. Nothing when there is none.
stop_signal_run_pid() {
	local prom="$1" pid
	for pid in $(pgrep -x "$(basename "$VMSYNC_BIN")" 2>/dev/null); do
		if tr '\0' '\n' 2>/dev/null <"/proc/$pid/cmdline" | grep_q -xF -- "$prom"; then
			printf '%s' "$pid"
			return 0
		fi
	done
	return 0
}

# stop_signal_send LOG MARKER PROM COUNT OUT -- wait for the run writing LOG to
# say MARKER, then send it COUNT stop signals, three hundredths of a second
# apart, and write to OUT how many it was sent. Runs in the background beside
# the sync it watches; the stage ends it.
#
# It looks a hundred times a second: what 33e signals a run for lasts as long
# as libvirt takes to start a backup job.
#
# OUT is written as each signal goes, and nothing follows the last one: a run
# that ends at once on a signal has the stage end this watcher a moment later,
# and what was sent by then has to be on record.
stop_signal_send() {
	local log_file="$1" marker="$2" prom="$3" count="$4" out="$5" i=0 pid sent=0
	while [ $i -lt 60000 ]; do
		if grep -q -- "$marker" "$log_file" 2>/dev/null; then
			pid="$(stop_signal_run_pid "$prom")"
			printf 'sent=0\n' >"$out"
			while [ -n "$pid" ] && [ "$sent" -lt "$count" ]; do
				[ "$sent" = 0 ] || sleep 0.03
				kill -TERM "$pid" 2>/dev/null || break
				sent=$((sent + 1))
				printf 'sent=%s\n' "$sent" >"$out"
			done
			return 0
		fi
		sleep 0.01
		i=$((i + 1))
	done
	return 0
}

# stop_signal_after_copy LOG PROM OUT -- wait for the run writing LOG to say
# that every disk it reads is complete, then send it one stop signal at once,
# and write to OUT whether it was sent. Runs in the background beside the sync
# it watches; the stage ends it.
#
# The run says once for each disk that it reads it, and once that it is
# complete. What the run does after the last of those lines is what this is
# for: it stops its exports and stamps the replica before it keeps its
# checkpoint, and a signal that lands there has the cleanup remove a checkpoint
# the run is about to record.
stop_signal_after_copy() {
	local log_file="$1" prom="$2" out="$3" i=0 disks complete pid
	while [ $i -lt 60000 ]; do
		disks="$(grep -c 'reading disk via libvirt backup NBD tcp export' "$log_file" 2>/dev/null || true)"
		complete="$(grep -c 'disk sync complete' "$log_file" 2>/dev/null || true)"
		if [ "${disks:-0}" -gt 0 ] && [ "${complete:-0}" -ge "${disks:-0}" ]; then
			pid="$(stop_signal_run_pid "$prom")"
			if [ -n "$pid" ] && kill -TERM "$pid" 2>/dev/null; then
				printf 'sent=1\n' >"$out"
			else
				printf 'sent=0\n' >"$out"
			fi
			return 0
		fi
		sleep 0.01
		i=$((i + 1))
	done
	return 0
}

# stop_signal_ended_clean LOG -- whether the run writing LOG was told a second
# time to stop, went on with its cleanup, and ended through it.
stop_signal_ended_clean() {
	local log_file="$1"
	grep -q 'received stop signal number 2 while the cleanup is running' "$log_file" 2>/dev/null || return 1
	grep -q 'cleanup complete, forcing process exit' "$log_file" 2>/dev/null || return 1
	! grep -q 'exiting NOW without finishing the cleanup' "$log_file" 2>/dev/null
}

# stop_signal_before_start LOG -- whether the run writing LOG was told to stop
# before the start of its backup job had answered. It says that it received the
# signal before it says which port its backup job exports the disks on, which
# is the first thing a run says once that start has answered, or it never says
# the latter at all.
#
# It answers by its exit status, so it is only ever asked in a condition, where
# a line that is not in the log yet ends nothing.
stop_signal_before_start() {
	local log_file="$1" told started
	told="$(grep -n -m1 'received signal' "$log_file" 2>/dev/null | cut -d: -f1)"
	started="$(grep -n -m1 'source nbd port in use.*kind=nbd_export' "$log_file" 2>/dev/null | cut -d: -f1)"
	[ -n "$told" ] || return 1
	[ -z "$started" ] || [ "$told" -lt "$started" ]
}

# stop_signal_kill_at_commit LOG PROM -- wait for the run writing LOG to say
# that it commits, then end it with SIGKILL. Runs in the background beside the
# sync it watches; the stage ends it.
#
# SIGKILL is the end that no cleanup answers, so what the run has written on
# the replica by then is all the next sync has to go on. The run says that it
# commits once for each disk. The first time is the one waited for: the record
# of the commit is on the replica before that line.
stop_signal_kill_at_commit() {
	local log_file="$1" prom="$2" i=0 pid
	while [ $i -lt 60000 ]; do
		if grep -q -- 'Committing changes to base' "$log_file" 2>/dev/null; then
			pid="$(stop_signal_run_pid "$prom")"
			[ -z "$pid" ] || kill -KILL "$pid" 2>/dev/null || true
			return 0
		fi
		sleep 0.01
		i=$((i + 1))
	done
	return 0
}

# stop_signal_commit_over -- wait until no qemu-img on the target names a disk
# of the replica, two minutes at the most. The commit of a run that was killed
# goes on without it, and what it leaves can only be read once it has ended.
stop_signal_commit_over() {
	local i=0 paths path running busy
	paths="$(target_disk_paths)"
	while [ $i -lt 120 ]; do
		running="$(ssh_host_cmd "$TARGET_HOST" "pgrep -a -x qemu-img || true" 2>/dev/null || true)"
		busy=no
		while IFS= read -r path; do
			[ -n "$path" ] || continue
			if printf '%s\n' "$running" | grep_q -F -- "$path"; then busy=yes; fi
		done <<<"$paths"
		[ "$busy" = yes ] || return 0
		sleep 1
		i=$((i + 1))
	done
	return 0
}

# stop_signal_disk_ahead -- the first disk of the replica whose file on the
# target is newer than the time the replica records for it, or nothing.
#
# That time is what a sync compares the file with before it copies. A file that
# is ahead of it, with nothing on record to say why, is refused as written by
# somebody else: by that sync, and by every one after it.
stop_signal_disk_ahead() {
	local stamps dev pair stamp path mtime
	stamps="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replica_written_at)"
	for dev in $(source_qcow_devs); do
		stamp=""
		for pair in ${stamps//,/ }; do
			[ "${pair%%=*}" != "$dev" ] || stamp="${pair#*=}"
		done
		path="$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$dev")" || true
		mtime="$(ssh_host_cmd "$TARGET_HOST" stat -c '%Y' "$path" 2>/dev/null)" || true
		# A time that is missing on either side, or is not a number, is not a
		# comparison: the test fails, quietly, and the disk is not ahead.
		if [ "$mtime" -gt "$stamp" ] 2>/dev/null; then
			printf '%s' "$dev"
			return 0
		fi
	done
	return 0
}

# stop_signal_record_names RECORD DEV -- whether RECORD, the disks a replica
# records a commit as started into, names DEV. It answers by its exit status,
# so it is only ever asked in a condition.
stop_signal_record_names() {
	case ",$1," in
	*",$2,"*) return 0 ;;
	esac
	return 1
}

# stop_signal_replica_state -- what a sync that stands down has to leave as it
# found it: the replica's record of a commit, the time it records for each
# disk, and the size and the time of every disk file on the target and of the
# deltas beside them.
stop_signal_replica_state() {
	local path files=""
	while IFS= read -r path; do
		[ -z "$path" ] || files="$files '$path' '$path'_*"
	done < <(target_disk_paths)
	printf '%s|%s|' "$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replica_committing)" \
		"$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replica_written_at)"
	# A disk with no delta beside it leaves its pattern unmatched, which stat
	# says and ends on: neither is this function's to pass on.
	[ -z "$files" ] || ssh_host_cmd "$TARGET_HOST" "stat -c '%n %s %Y' $files" 2>/dev/null | tr '\n' ';' || true
}

# stop_signal_killed_in_commit SC PHASE -- a sync of phase PHASE killed when it
# says that it commits, tried up to three times. STOP_SIGNAL_AHEAD is then the
# disk of the replica whose file is newer than the time on record for it, and
# empty when no try left one.
#
# It runs in the stage's own shell and answers in a variable, because
# bench_sync leaves the run's exit and its log there for the stage to read.
stop_signal_killed_in_commit() {
	local sc="$1" phase="$2" try=0 watch
	while [ "$try" -lt 3 ]; do
		try=$((try + 1))
		# Something to commit, where the guest can be asked to write it. A run
		# with nothing to commit never says that it commits, and is not killed.
		if [ "$GUEST_DIRTY" = yes ] && guest_exec_available; then guest_dirty || true; fi
		rm -f "$RUN_DIR/logs/$sc.$phase.log"
		stop_signal_kill_at_commit "$RUN_DIR/logs/$sc.$phase.log" "$RUN_DIR/prom/$sc.$phase.prom" &
		watch=$!
		bench_sync "$sc" "$phase"
		kill "$watch" 2>/dev/null || true
		wait "$watch" 2>/dev/null || true
		stop_signal_commit_over
		STOP_SIGNAL_AHEAD="$(stop_signal_disk_ahead)"
		[ -z "$STOP_SIGNAL_AHEAD" ] || break
	done
}

# A delta file is what a sync copies a disk's changes into before it commits
# them: the disk's own name, then _vmsync-cpt- and the checkpoint the copy was
# taken against. A sync that ends well leaves none beside the replica's disks.
# A run that was killed in its commit leaves its own, and the next sync
# finishes that commit from them.

# stop_signal_delta_patterns -- one shell pattern for each disk of the replica,
# which the delta files beside that disk match, on one line.
stop_signal_delta_patterns() {
	local path
	while IFS= read -r path; do
		[ -z "$path" ] || printf " '%s'_vmsync-cpt-*" "$path"
	done < <(target_disk_paths)
}

# stop_signal_delta_files -- the delta files beside the disks of the replica,
# on one line, or nothing when there is none.
stop_signal_delta_files() {
	local patterns
	patterns="$(stop_signal_delta_patterns)"
	# A disk with no delta file beside it leaves its pattern unmatched, which ls
	# says and ends on: neither is this function's to pass on.
	[ -z "$patterns" ] || ssh_host_cmd "$TARGET_HOST" "ls -d $patterns" 2>/dev/null | tr '\n' ' ' | sed 's/ $//' || true
}

# stop_signal_remove_delta_files -- remove them, which is what somebody who
# tidies the replica's datastore does. It is what 33h tampers with.
stop_signal_remove_delta_files() {
	local patterns
	patterns="$(stop_signal_delta_patterns)"
	[ -z "$patterns" ] || ssh_host_cmd "$TARGET_HOST" "rm -f $patterns" >/dev/null 2>&1 || true
}

# stop_signal_plant_delta_file DISK -- leave an empty file beside DISK on the
# target that is named like a delta file. No sync made it and none will name
# it again, which is what a delta file of a chain of checkpoints that a
# rebuild drops is. A rebuild has to take it away with the disk.
stop_signal_plant_delta_file() {
	ssh_host_cmd "$TARGET_HOST" "touch '$1'_vmsync-cpt-bench-planted" >/dev/null 2>&1 || true
}

# stop_signal_aside_files DISK -- what is set aside for DISK on the target: the
# disk under the name a rebuild gave it, and the delta files that went with
# it, one name to a line, or nothing when there is none.
stop_signal_aside_files() {
	# A disk with nothing set aside leaves the pattern unmatched, which ls says
	# and ends on: neither is this function's to pass on.
	ssh_host_cmd "$TARGET_HOST" "ls -1d '$1'.vmsync-replaced-*" 2>/dev/null || true
}

# stop_signal_aside_pair DISK FILES -- whether FILES, as stop_signal_aside_files
# lists them, is DISK set aside under one stamp and, under that same name, the
# delta file stop_signal_plant_delta_file left beside it: those two and nothing
# else. It answers by its exit status, so it is only ever asked in a condition.
stop_signal_aside_pair() {
	local disk="$1" files="$2" stamp
	stamp="${files%%$'\n'*}"
	stamp="${stamp#"$disk".vmsync-replaced-}"
	case "$stamp" in
	'' | *[!0-9]*) return 1 ;;
	esac
	[ "$files" = "$disk.vmsync-replaced-$stamp"$'\n'"$disk.vmsync-replaced-${stamp}_vmsync-cpt-bench-planted" ]
}

# stop_signal_sets_aside SC -- 33i: a rebuild that sets the disks aside, with a
# file named like a delta file beside the first of them.
#
# It is a function of its own because the stage ends in two places, and this
# phase is made at both: it needs a pair that can be rebuilt and nothing else.
stop_signal_sets_aside() {
	local sc="$1" ok disk saved_action left aside
	local -a disks=()
	mapfile -t disks < <(target_disk_paths)
	disk="${disks[0]:-}"
	if [ -z "$disk" ]; then
		ungraded_row "$sc" "aside: a rebuild that sets a disk aside sets the delta files beside it aside under its name" N/A "the disks of $TARGET_DOMAIN could not be read from its definition, so there is no disk to leave a file beside"
		ungraded_row "$sc" "aside: the sync after that rebuild is incremental and verifies" N/A "no rebuild was made"
		return 0
	fi
	# What is counted below is this rebuild's, and the file left beside the
	# disk is the only one there: a delta file of a run this stage killed would
	# be set aside with it, and so would what an earlier rebuild set aside.
	stop_signal_remove_delta_files
	sweep_replaced_disks
	stop_signal_plant_delta_file "$disk"
	# Whatever the bench is set to: this rebuild sets aside what it replaces.
	saved_action="$REPLACED_DISK_ACTION"
	REPLACED_DISK_ACTION=rename
	bench_sync "$sc" rebuilt-aside -reinit
	REPLACED_DISK_ACTION="$saved_action"
	left="$(stop_signal_delta_files)"
	aside="$(stop_signal_aside_files "$disk")"
	if bench_sync_ok && grep_q 'reinit: set aside the delta files' "$RUN_LOG" && [ -z "$left" ] && stop_signal_aside_pair "$disk" "$aside"; then ok=0; else ok=1; fi
	fo_check "$sc" "aside: a rebuild that sets a disk aside sets the delta files beside it aside under its name" "$ok" \
		"exit=$RUN_RC with -reinit and -replaced-disk-action=rename, the delta files beside the replica's disks are '$left' after it, want none, and $RUN_LOG has to say 'reinit: set aside the delta files'. Set aside for $disk on $TARGET_HOST: '$(printf '%s' "$aside" | tr '\n' ' ')', want that disk as <disk>.vmsync-replaced-<stamp> and, under that same name, the file this stage left beside it: <disk>.vmsync-replaced-<stamp>_vmsync-cpt-bench-planted, and nothing else. A delta file that is removed is what would have completed a disk whose commit did not end, and one that stays beside the new disk is one a promotion refuses over. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
	# A full copy of every disk and that file: nothing in this stage reads
	# them again.
	sweep_replaced_disks
	bench_sync "$sc" after-aside -verify=fast
	if bench_sync_ok && grep_q 'starting incremental pull backup' "$RUN_LOG"; then ok=0; else ok=1; fi
	fo_check "$sc" "aside: the sync after that rebuild is incremental and verifies" "$ok" \
		"exit=$RUN_RC, and it is incremental only if $RUN_LOG says 'starting incremental pull backup'. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
}

# 33g's writer on the TARGET: a qemu-nbd that exports a disk of the replica
# read-write and serves nobody. It holds the image the way a commit does, with
# the lock qemu takes on an image it writes, and it writes nothing. A unix
# socket and not a port, for the reason given at SUPERVISE_NBD_SOCK.
STOP_SIGNAL_HOLD_SOCK="/tmp/vmsync-bench-stop-signal-hold.sock"
STOP_SIGNAL_HOLD_PID="/tmp/vmsync-bench-stop-signal-hold.pid"

# stop_signal_hold_begin IMAGE -- start that qemu-nbd on IMAGE. --fork returns
# once the image is open, so the image is held by the time this returns.
stop_signal_hold_begin() {
	ssh_host_cmd "$TARGET_HOST" "rm -f '$STOP_SIGNAL_HOLD_SOCK' '$STOP_SIGNAL_HOLD_PID'; qemu-nbd --fork -f qcow2 -k '$STOP_SIGNAL_HOLD_SOCK' --pid-file '$STOP_SIGNAL_HOLD_PID' '$1'" >/dev/null 2>&1 || true
}

# stop_signal_hold_alive -- "yes" when that qemu-nbd is there, "no" when it is
# not, and nothing when the target could not be asked.
#
# The process the pid file names has to be the one whose command line names
# the socket. A pid file outlives its process, so the number in it may be
# somebody else's by now; and whatever else it may hold names no process whose
# command line does.
stop_signal_hold_alive() {
	ssh_host_cmd "$TARGET_HOST" "p=\$(cat '$STOP_SIGNAL_HOLD_PID' 2>/dev/null || true); \
if tr '\\0' ' ' < \"/proc/\$p/cmdline\" 2>/dev/null | grep -qF '$STOP_SIGNAL_HOLD_SOCK'; then echo yes; else echo no; fi" 2>/dev/null |
		tr -dc 'a-z' || true
}

# stop_signal_hold_end -- end that qemu-nbd, wait for it to let go of the
# image, and remove what it left. SIGTERM first, which has it close the image
# in order, and SIGKILL after five seconds. Nothing is signalled unless the
# pid file names that qemu-nbd, as stop_signal_hold_alive reads it.
stop_signal_hold_end() {
	ssh_host_cmd "$TARGET_HOST" "p=\$(cat '$STOP_SIGNAL_HOLD_PID' 2>/dev/null || true); \
if tr '\\0' ' ' < \"/proc/\$p/cmdline\" 2>/dev/null | grep -qF '$STOP_SIGNAL_HOLD_SOCK'; then kill \"\$p\" 2>/dev/null || true; \
i=0; while [ \$i -lt 5 ] && kill -0 \"\$p\" 2>/dev/null; do sleep 1; i=\$((i + 1)); done; kill -9 \"\$p\" 2>/dev/null || true; fi; \
rm -f '$STOP_SIGNAL_HOLD_SOCK' '$STOP_SIGNAL_HOLD_PID'" >/dev/null 2>&1 || true
}

stage_stop_signal() {
	log "=== Stage 33: a stop signal ends a run through its cleanup ==="
	local sc=stop-signal ok before out watch sent state try last after ahead record left saved_action

	if [ "$DRY_RUN" = yes ]; then
		results_row "$CSV" "$sc" dryrun DRYRUN "" "" "" "" "" "SKIP dry run"
		return 0
	fi
	if [ -z "${TAMPER_DISK_DEV:-}" ]; then
		warn "SKIP stage 33: needs TAMPER_DISK_DEV in $CONF -- it names the disk whose export tells whose backup job is running on the source."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP TAMPER_DISK_DEV unset"
		return 0
	fi
	if [ "$(dom_state "$SOURCE_URI" "$SOURCE_DOMAIN" 2>/dev/null || true)" != running ]; then
		warn "SKIP stage 33: $SOURCE_DOMAIN is not running, and a stop signal has the most to undo on a running guest."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP source not running"
		return 0
	fi
	stage_needs_target_shutoff "$CSV" "$sc" "stage stop-signal" || return 0
	if virsh_uri "$SOURCE_URI" backup-dumpxml "$SOURCE_DOMAIN" >/dev/null 2>&1; then
		warn "SKIP stage 33: a backup job is already running on $SOURCE_DOMAIN. It may be a real one, so this stage does not touch it."
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP a backup job is already running"
		return 0
	fi

	# The stage needs a pair whose syncs succeed, or a failure below would be
	# anybody's.
	bench_sync "$sc" baseline
	if ! bench_sync_ok; then
		warn "SKIP stage 33: the baseline sync failed, so a failure below would prove nothing. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
		results_row "$CSV" "$sc" precondition "" "" "" "" "" "" "SKIP baseline sync failed"
		return 0
	fi
	out="$RUN_DIR/stop-signal.sent"

	# --- 33a: told twice to stop, with its backup job open --------------------
	before="$(source_own_checkpoints | tr '\n' ' ')"
	stop_signal_send "$RUN_DIR/logs/$sc.two-signals.log" 'TEST FAULT stall-after-backup-start' "$RUN_DIR/prom/$sc.two-signals.prom" 2 "$out" &
	watch=$!
	bench_sync "$sc" two-signals -test=stall-after-backup-start
	kill "$watch" 2>/dev/null || true
	wait "$watch" 2>/dev/null || true
	if grep_q 'unknown -test fault' "$RUN_LOG"; then
		fo_check "$sc" "a run can be held still with its backup job open" 1 \
			"this vmsync does not know -test=stall-after-backup-start, so nothing in this stage can be staged with it. $(log_reason "$RUN_LOG")"
		return 0
	fi
	sent="$(sed -n 's/^sent=//p' "$out" 2>/dev/null || true)"
	if [ "${sent:-0}" = 2 ] && [ "$RUN_RC" != 0 ] && stop_signal_ended_clean "$RUN_LOG"; then ok=0; else ok=1; fi
	fo_check "$sc" "two-signals: a run told twice to stop ends through its cleanup" "$ok" \
		"${sent:-0} of 2 signals were sent, exit=$RUN_RC, and $RUN_LOG has to say 'received stop signal number 2 while the cleanup is running' and then 'cleanup complete', and not that it is 'exiting NOW'. A run that ends at its second signal leaves its guest frozen and its backup job open, and two signals are what vmsync-agent's unit sends. $(log_reason "$RUN_LOG")"
	if grep_q 'Stop signal number 5 forces an immediate exit' "$RUN_LOG"; then ok=0; else ok=1; fi
	fo_check "$sc" "two-signals: the run says which stop signal would end it" "$ok" \
		"$RUN_LOG does not say 'Stop signal number 5 forces an immediate exit': an operator whose run does not end has to be told how many it takes"
	frozen_start_left_clean "$sc" "$before" two-signals

	# --- 33b: told twice to stop, with its guest frozen ----------------------
	before="$(source_own_checkpoints | tr '\n' ' ')"
	rm -f "$out"
	stop_signal_send "$RUN_DIR/logs/$sc.frozen.log" 'TEST FAULT slow-backup-start' "$RUN_DIR/prom/$sc.frozen.prom" 2 "$out" &
	watch=$!
	bench_sync "$sc" frozen -test=slow-backup-start
	kill "$watch" 2>/dev/null || true
	wait "$watch" 2>/dev/null || true
	sent="$(sed -n 's/^sent=//p' "$out" 2>/dev/null || true)"
	state="$(frozen_start_guest_state)"
	if grep_q 'needs a guest that could be frozen' "$RUN_LOG"; then
		ungraded_row "$sc" "frozen: a guest frozen when its run is told twice to stop is thawed" N/A "the guest could not be frozen, so there was nothing to thaw"
	else
		if [ "${sent:-0}" = 2 ] && [ "$state" = thawed ] && stop_signal_ended_clean "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "frozen: a guest frozen when its run is told twice to stop is thawed" "$ok" \
			"${sent:-0} of 2 signals were sent, the guest's agent says its filesystems are '${state:-nothing, it does not answer}' after the run, want 'thawed', and $RUN_LOG has to say 'received stop signal number 2 while the cleanup is running' and then 'cleanup complete'. A guest left frozen blocks on every write until somebody thaws it by hand. $(log_reason "$RUN_LOG")"
		# The stage does not leave a guest frozen behind it either.
		if [ "$state" = frozen ]; then
			warn "stage 33: $SOURCE_DOMAIN was left with its filesystems frozen; thawing it"
			virsh_uri "$SOURCE_URI" domfsthaw "$SOURCE_DOMAIN" >/dev/null 2>&1 || true
		fi
		frozen_start_left_clean "$sc" "$before" frozen
	fi

	# --- 33c: told five times to stop ----------------------------------------
	try=0
	while [ "$try" -lt 3 ]; do
		try=$((try + 1))
		rm -f "$RUN_DIR/logs/$sc.five-signals.log"
		stop_signal_send "$RUN_DIR/logs/$sc.five-signals.log" 'TEST FAULT stall-after-backup-start' "$RUN_DIR/prom/$sc.five-signals.prom" 5 "$out" &
		watch=$!
		bench_sync "$sc" five-signals -test=stall-after-backup-start
		kill "$watch" 2>/dev/null || true
		wait "$watch" 2>/dev/null || true
		! grep_q 'received stop signal number 5' "$RUN_LOG" || break
	done
	if grep_q 'received stop signal number 5' "$RUN_LOG"; then
		if [ "$RUN_RC" != 0 ] && grep_q 'received stop signal number 4 while the cleanup is running' "$RUN_LOG" &&
			grep_q 'received stop signal number 5: exiting NOW without finishing the cleanup' "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "five-signals: the fifth stop signal ends the run, and the run says so" "$ok" \
			"exit=$RUN_RC, and $RUN_LOG has to say 'received stop signal number 4 while the cleanup is running' and then 'received stop signal number 5: exiting NOW without finishing the cleanup'. The fifth is the way out of a cleanup that does not end, and the one before it is not. $(log_reason "$RUN_LOG")"
	else
		ungraded_row "$sc" "five-signals: the fifth stop signal ends the run, and the run says so" N/A "in three tries the run had ended before a fifth signal reached it"
	fi
	# A run ended without its cleanup may leave its backup job and its
	# checkpoint on the source. Both are the next sync's to remove.
	bench_sync "$sc" after-five-signals -verify=fast
	if bench_sync_ok && grep_q 'starting incremental pull backup' "$RUN_LOG" && [ -z "$(source_job_export)" ]; then ok=0; else ok=1; fi
	fo_check "$sc" "five-signals: the next sync is incremental, verifies and leaves no backup job" "$ok" \
		"exit=$RUN_RC, the source shows backup job '$(source_job_export)' after it, and it is incremental only if $RUN_LOG says 'starting incremental pull backup'. Whatever a run that was ended without its cleanup left on the source, the sync after it has to remove. $(log_reason "$RUN_LOG")$(bench_sync_hint)"

	# --- 33d: told to stop when its last disk is complete --------------------
	try=0
	while [ "$try" -lt 3 ]; do
		try=$((try + 1))
		last="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
		rm -f "$RUN_DIR/logs/$sc.after-copy.log"
		stop_signal_after_copy "$RUN_DIR/logs/$sc.after-copy.log" "$RUN_DIR/prom/$sc.after-copy.prom" "$out" &
		watch=$!
		bench_sync "$sc" after-copy
		kill "$watch" 2>/dev/null || true
		wait "$watch" 2>/dev/null || true
		! grep_q 'removed checkpoint' "$RUN_LOG" || break
	done
	if grep_q 'removed checkpoint' "$RUN_LOG"; then
		after="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" last_checkpoint)"
		if [ "$RUN_RC" != 0 ] && [ -n "$last" ] && [ "$after" = "$last" ]; then ok=0; else ok=1; fi
		fo_check "$sc" "after-copy: a run whose checkpoint its cleanup removed does not record it on the replica" "$ok" \
			"exit=$RUN_RC, the replica's last_checkpoint was '$last' and is '$after', and $RUN_LOG says the cleanup 'removed checkpoint'. A replica that names a checkpoint its source no longer has is refused by every sync that follows. $(log_reason "$RUN_LOG")"
	else
		ungraded_row "$sc" "after-copy: a run whose checkpoint its cleanup removed does not record it on the replica" N/A "in three tries the signal did not land between the end of the copy and the moment the run keeps its checkpoint"
	fi
	bench_sync "$sc" after-after-copy -verify=fast
	if bench_sync_ok && grep_q 'starting incremental pull backup' "$RUN_LOG"; then ok=0; else ok=1; fi
	fo_check "$sc" "after-copy: the sync after a run stopped at the end of its copy is incremental and verifies" "$ok" \
		"exit=$RUN_RC, and it is incremental only if $RUN_LOG says 'starting incremental pull backup'. A run that is stopped must cost the pair nothing. $(log_reason "$RUN_LOG")$(bench_sync_hint)"

	# --- 33e: told to stop while its backup job is being started --------------
	try=0
	while [ "$try" -lt 3 ]; do
		try=$((try + 1))
		before="$(source_own_checkpoints | tr '\n' ' ')"
		rm -f "$RUN_DIR/logs/$sc.start.log"
		rm -f "$out"
		stop_signal_send "$RUN_DIR/logs/$sc.start.log" 'starting [a-z]* pull backup' "$RUN_DIR/prom/$sc.start.prom" 2 "$out" &
		watch=$!
		bench_sync "$sc" start
		kill "$watch" 2>/dev/null || true
		wait "$watch" 2>/dev/null || true
		! stop_signal_before_start "$RUN_LOG" || break
	done
	sent="$(sed -n 's/^sent=//p' "$out" 2>/dev/null || true)"
	state="$(frozen_start_guest_state)"
	if stop_signal_before_start "$RUN_LOG"; then
		if [ "${sent:-0}" = 2 ] && [ "$RUN_RC" != 0 ] && [ "$state" != frozen ] && stop_signal_ended_clean "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "start: a run told to stop while its backup job is being started ends through its cleanup" "$ok" \
			"${sent:-0} of 2 signals were sent, exit=$RUN_RC, the guest's agent says its filesystems are '${state:-nothing, it does not answer}' after the run, and $RUN_LOG has to say 'received stop signal number 2 while the cleanup is running' and then 'cleanup complete'. $(log_reason "$RUN_LOG")"
	else
		ungraded_row "$sc" "start: a run told to stop while its backup job is being started ends through its cleanup" N/A "in three tries the signals did not reach the run before the start of its backup job had answered, so what is checked below is a run stopped after its start"
	fi
	# The stage does not leave a guest frozen behind it either.
	if [ "$state" = frozen ]; then
		warn "stage 33: $SOURCE_DOMAIN was left with its filesystems frozen; thawing it"
		virsh_uri "$SOURCE_URI" domfsthaw "$SOURCE_DOMAIN" >/dev/null 2>&1 || true
	fi
	# libvirt shows no job until it has made one, and the cleanup looks once: a
	# job that appears after it has looked stays open until the next sync.
	frozen_start_left_clean "$sc" "$before" start

	# --- 33f: killed while it commits ----------------------------------------
	stop_signal_killed_in_commit "$sc" commit-killed
	ahead="$STOP_SIGNAL_AHEAD"
	if [ -z "$ahead" ]; then
		ungraded_row "$sc" "commit-killed: a run killed while it commits has left the record of that commit on the replica" N/A "in three tries no run was killed between the start of its commit and the moment it records the end of it"
		ungraded_row "$sc" "commit-running: a sync stands down while a disk that record names is still being written" N/A "it is staged on what a run killed in its commit leaves, and none was"
		ungraded_row "$sc" "commit-killed: the next sync finishes that commit from its delta files and takes the record away" N/A "no run was killed in its commit"
		ungraded_row "$sc" "commit-killed: the replica compares equal to its source after it" N/A "no run was killed in its commit"
		ungraded_row "$sc" "delta-gone: a sync refuses a commit whose delta file is gone, and says that a rebuild repairs it" N/A "it is staged on a run killed in its commit, and none was"
		ungraded_row "$sc" "delta-gone: a rebuild repairs that replica and leaves no delta file beside its disks" N/A "no run was killed in its commit"
		ungraded_row "$sc" "delta-gone: the rebuilt replica syncs incrementally and compares equal to its source" N/A "no run was killed in its commit"
		stop_signal_sets_aside "$sc"
		return 0
	fi
	record="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replica_committing)"
	if stop_signal_record_names "$record" "$ahead"; then ok=0; else ok=1; fi
	fo_check "$sc" "commit-killed: a run killed while it commits has left the record of that commit on the replica" "$ok" \
		"the file of $ahead on the target is newer than the time the replica records for it, and the replica's replica_committing is '$record', want it to name $ahead. With no such record the next sync takes that file for one somebody else wrote and refuses the replica, and so does every sync after it. $(log_reason "$RUN_LOG")"

	# --- 33g: a sync started while that disk is still being written ----------
	if [ "$ok" = 0 ]; then
		stop_signal_hold_begin "$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$ahead")"
		if [ "$(stop_signal_hold_alive)" = yes ]; then
			before="$(stop_signal_replica_state)"
			bench_sync "$sc" commit-running
			after="$(stop_signal_replica_state)"
			state="$(stop_signal_hold_alive)"
			if [ "$RUN_RC" = 75 ] && grep_q 'standing down and leaving the replica as it is' "$RUN_LOG" && [ "$after" = "$before" ] && [ "$state" = yes ]; then ok=0; else ok=1; fi
			fo_check "$sc" "commit-running: a sync stands down while a disk that record names is still being written" "$ok" \
				"exit=$RUN_RC, want 75, and $RUN_LOG has to say 'standing down and leaving the replica as it is'. The replica's record, its recorded times and its files were '$before' and are '$after', want them unchanged, and the qemu-nbd that holds $ahead open is there after the run: '${state:-the target could not be asked}', want 'yes'. A sync that starts beside a commit that still writes replaces the delta that commit is reading. $(log_reason "$RUN_LOG")"
		else
			ungraded_row "$sc" "commit-running: a sync stands down while a disk that record names is still being written" SKIP "no qemu-nbd could be started on $TARGET_HOST to hold $ahead open for writing"
		fi
		stop_signal_hold_end
	else
		ungraded_row "$sc" "commit-running: a sync stands down while a disk that record names is still being written" N/A "the replica has no record of a commit for a sync to stand down for"
	fi

	# The next sync finishes that commit before it copies anything: it commits
	# the delta files the killed run left, again, and only then goes on as the
	# incremental it is.
	bench_sync "$sc" after-commit-killed
	record="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replica_committing)"
	left="$(stop_signal_delta_files)"
	if bench_sync_ok && grep_q 'left unfinished is finished' "$RUN_LOG" && grep_q 'starting incremental pull backup' "$RUN_LOG" && [ -z "$record" ] && [ -z "$left" ]; then ok=0; else ok=1; fi
	fo_check "$sc" "commit-killed: the next sync finishes that commit from its delta files and takes the record away" "$ok" \
		"exit=$RUN_RC, the replica's replica_committing is '$record' after it, want none, the delta files beside its disks are '$left', want none, and $RUN_LOG has to say that the commit a previous run 'left unfinished is finished' and 'starting incremental pull backup'. A run killed in its commit must cost the pair the time to commit again and nothing else, and the replica must be whole before that sync copies anything. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
	bench_sync "$sc" verified-commit-killed -verify=full
	if bench_sync_ok && grep_q 'starting incremental pull backup' "$RUN_LOG"; then ok=0; else ok=1; fi
	fo_check "$sc" "commit-killed: the replica compares equal to its source after it" "$ok" \
		"exit=$RUN_RC with -verify=full, which reads every block of both sides, and it is incremental only if $RUN_LOG says 'starting incremental pull backup'. A commit that stopped part-way leaves a disk that is neither its old self nor its new one, and only a comparison of the whole disk shows that the sync after it put that right. $(log_reason "$RUN_LOG")$(bench_sync_hint)"

	# --- 33h: the delta file of such a commit is gone -------------------------
	stop_signal_killed_in_commit "$sc" delta-gone-killed
	ahead="$STOP_SIGNAL_AHEAD"
	record="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replica_committing)"
	if [ -z "$ahead" ] || ! stop_signal_record_names "$record" "$ahead"; then
		ungraded_row "$sc" "delta-gone: a sync refuses a commit whose delta file is gone, and says that a rebuild repairs it" N/A "in three tries no second run was killed in its commit with the record of it left on the replica"
		ungraded_row "$sc" "delta-gone: a rebuild repairs that replica and leaves no delta file beside its disks" N/A "no second run was killed in its commit"
		ungraded_row "$sc" "delta-gone: the rebuilt replica syncs incrementally and compares equal to its source" N/A "no second run was killed in its commit"
		# Whatever those tries left, an ordinary sync puts right.
		bench_sync "$sc" after-delta-gone-killed
	else
		stop_signal_remove_delta_files
		before="$(stop_signal_replica_state)"
		bench_sync "$sc" delta-gone
		after="$(stop_signal_replica_state)"
		if [ "$RUN_RC" != 0 ] && [ "$RUN_RC" != 75 ] && grep_q 'the delta file that would finish it is gone' "$RUN_LOG" && grep_q 'rebuild this replica with -reinit' "$RUN_LOG" && [ "$after" = "$before" ]; then ok=0; else ok=1; fi
		fo_check "$sc" "delta-gone: a sync refuses a commit whose delta file is gone, and says that a rebuild repairs it" "$ok" \
			"exit=$RUN_RC, want a failure that is not 75, and $RUN_LOG has to say 'the delta file that would finish it is gone' and 'rebuild this replica with -reinit'. The replica's record, its recorded times and its files were '$before' and are '$after', want them unchanged. The delta files of $record were removed from $TARGET_HOST before that sync. A sync that copied into that replica all the same would leave a delta file of its own beside a record that is still there, and the sync after it would commit that one as if it finished the commit. $(log_reason "$RUN_LOG")"
		# A file named like a delta file, beside the disk that commit was
		# writing. Whatever the bench is set to, this rebuild deletes the disks
		# it replaces: the file has to go with its disk.
		stop_signal_plant_delta_file "$(disk_source_path "$TARGET_URI" "$TARGET_DOMAIN" "$ahead")"
		saved_action="$REPLACED_DISK_ACTION"
		REPLACED_DISK_ACTION=delete
		bench_sync "$sc" rebuilt-delta-gone -reinit
		REPLACED_DISK_ACTION="$saved_action"
		record="$(vmsync_meta_field "$TARGET_URI" "$TARGET_DOMAIN" replica_committing)"
		left="$(stop_signal_delta_files)"
		if bench_sync_ok && grep_q 'reinit: removed the delta files' "$RUN_LOG" && [ -z "$record" ] && [ -z "$left" ]; then ok=0; else ok=1; fi
		fo_check "$sc" "delta-gone: a rebuild repairs that replica and leaves no delta file beside its disks" "$ok" \
			"exit=$RUN_RC with -reinit and -replaced-disk-action=delete, the replica's replica_committing is '$record' after it, want none, the delta files beside its disks are '$left', want none, and $RUN_LOG has to say 'reinit: removed the delta files'. A file named like a delta file was left beside the disk of $ahead before the rebuild. One that stays there is one no later sync names again, and a promotion refuses over it. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
		bench_sync "$sc" verified-delta-gone -verify=full
		if bench_sync_ok && grep_q 'starting incremental pull backup' "$RUN_LOG"; then ok=0; else ok=1; fi
		fo_check "$sc" "delta-gone: the rebuilt replica syncs incrementally and compares equal to its source" "$ok" \
			"exit=$RUN_RC with -verify=full, which reads every block of both sides, and it is incremental only if $RUN_LOG says 'starting incremental pull backup'. $(log_reason "$RUN_LOG")$(bench_sync_hint)"
	fi

	# --- 33i: a rebuild that sets the disks aside ------------------------------
	stop_signal_sets_aside "$sc"

	# A pair that still does not sync would have every stage after this one
	# stand down at its baseline, for a reason that is this stage's.
	if ! bench_sync_ok; then
		warn "stage 33: the pair does not sync at the end of this stage; rebuilding the replica, so that what runs after it starts from a pair that does"
		bench_sync "$sc" rebuilt-after-commit-killed -reinit
	fi
}

stage_pattern() {
	case "$1" in
	# Anchored to the named sub-tests rather than a bare ^verify- , so a
	# run doing both stages does not fold stage 8's rows into stage 2's
	# verdict. "precondition" is in the list because a stage that stands
	# down records its reason under that name, and a reason nothing matches
	# is a reason nobody reads: the verdict would say "nothing recorded"
	# rather than why the stage skipped.
	verify) printf '^verify-(guard|baseline|fast|full|qemu-img|fast-bytes|full-bytes|cross|oracle|precondition)$' ;;
	checksum) printf '^checksum$' ;;
	reinit) printf '^reinit-after-failures$' ;;
	snapshot) printf '^ext-snapshot$' ;;
	define) printf '^define-(uuid-collision|rollback|metadata|snapshot|precondition)$' ;;
	failover) printf '^failover$' ;;
	fence-agent) printf '^fence-agent$' ;;
	verify-long) printf '^verify-long$' ;;
	retention) printf '^retention$' ;;
	restore) printf '^restore$' ;;
	invert) printf '^invert$' ;;
	wedge) printf '^wedge$' ;;
	# Anchored to the exact scenario name for stage 2's reason: a bare
	# ^verify- would fold all of stage 2's rows into this stage's verdict.
	verify-failure) printf '^verify-failure$' ;;
	commit-barrier) printf '^commit-barrier$' ;;
	# Anchored whole, so stage 3's ^reinit-after-failures$ and this one cannot
	# fold into each other on a run doing both.
	interrupted-reinit) printf '^interrupted-reinit$' ;;
	journal) printf '^journal$' ;;
	# "precondition" is in the list because this stage stands down on a target
	# whose filesystem has no reflink support, and that row has to belong to
	# stage 18's verdict rather than to whichever stage ran before it.
	colocated) printf '^(colocated|precondition)$' ;;
	# Same shape as stage 18: this one stands down on a target with no
	# TARGET_DISK_PATH, and that row belongs to stage 19's verdict.
	leftovers) printf '^(leftovers|precondition)$' ;;
	# Stage 20 stands down on several preconditions (no target domain, a target
	# that will not boot, no source chain to protect), and those rows belong to
	# its own verdict rather than to whichever stage ran before it.
	reinit-order) printf '^(reinit-order|precondition)$' ;;
	# Stage 21 stands down on several preconditions (no TARGET_HOST, no helper on
	# the target, a sync it could not stall), and those rows belong to its verdict.
	lock-lease) printf '^(lock-lease|precondition)$' ;;
	# Stage 22 is a PROBE rather than a test: it asks libvirt a question whose
	# answer decides a design. Its precondition rows belong to its own verdict.
	redefine-probe) printf '^(redefine-probe|precondition|cleanup)$' ;;
	# Stage 23 plants a bitmap in the chain's own name space on purpose, so its
	# cleanup row is a failure of the stage and belongs to its verdict.
	reinit-orphan) printf '^(reinit-orphan|precondition|stood-down|cleanup)$' ;;
	generation) printf '^(generation|precondition|stood-down|cleanup)$' ;;
	qmp-census) printf '^(qmp-census|precondition|stood-down|cleanup)$' ;;
	# Stage 28 attaches a raw disk to the SOURCE domain, so its stand-down and
	# cleanup rows belong to its own verdict: a stage that could not restore
	# the fixture is a failure of this stage, not of whichever ran next.
	ignore-disk) printf '^(ignore-disk|precondition|stood-down|cleanup)$' ;;
	# Stage 29 stands down on two preconditions (no TARGET_HOST, and 29d on a
	# target with no helper to compare against), and both belong to its verdict.
	no-helper) printf '^(no-helper|precondition)$' ;;
	source-job) printf '^(source-job|precondition)$' ;;
	relay-keepalive) printf '^(relay-keepalive|precondition)$' ;;
	frozen-start) printf '^(frozen-start|precondition)$' ;;
	stop-signal) printf '^(stop-signal|precondition)$' ;;
	supervise) printf '^(supervise|precondition)$' ;;
	exclude) printf '^(exclude|precondition)$' ;;
	*) printf '$^' ;; # matches nothing
	esac
}

# stage_number STAGE -> the number that stage's own heading uses, or "?".
#
# The summary table at the top of the report lists stages by KEY -- the name
# --stages takes -- while every section below is headed "## Stage N: ...". With
# nothing connecting them, a reader who sees "checksum FAIL" has to guess that
# the detail is under Stage 13, and the keys and numbers are not even in the
# same order (checksum is 13, wedge is 12, invert is 11).
#
# Kept here beside stage_pattern rather than derived from the headings, because
# the headings are prose inside each stage function and parsing them would make
# the report depend on their wording. A number missing from this list shows as
# "?" in one row instead of breaking the table.
stage_number() {
	case "$1" in
	matrix) printf '1' ;;
	verify) printf '2' ;;
	reinit) printf '3' ;;
	snapshot) printf '4' ;;
	define) printf '5' ;;
	failover) printf '6' ;;
	fence-agent) printf '7' ;;
	verify-long) printf '8' ;;
	retention) printf '9' ;;
	restore) printf '10' ;;
	invert) printf '11' ;;
	wedge) printf '12' ;;
	checksum) printf '13' ;;
	verify-failure) printf '14' ;;
	commit-barrier) printf '15' ;;
	interrupted-reinit) printf '16' ;;
	journal) printf '17' ;;
	colocated) printf '18' ;;
	leftovers) printf '19' ;;
	reinit-order) printf '20' ;;
	lock-lease) printf '21' ;;
	redefine-probe) printf '22' ;;
	reinit-orphan) printf '23' ;;
	supervise) printf '24' ;;
	exclude) printf '25' ;;
	generation) printf '26' ;;
	qmp-census) printf '27' ;;
	ignore-disk) printf '28' ;;
	no-helper) printf '29' ;;
	source-job) printf '30' ;;
	relay-keepalive) printf '31' ;;
	frozen-start) printf '32' ;;
	stop-signal) printf '33' ;;
	*) printf '?' ;;
	esac
}

# stage_verdict STAGE -> "STATUS<TAB>DETAIL". Never fails; an unknown stage
# reports SKIPPED rather than inventing a result.
stage_verdict() {
	local stage="$1"
	if [ "$stage" = matrix ]; then
		# DRYRUN is counted apart from both. A dry run prints command
		# lines and executes nothing, so its rows are evidence of nothing
		# -- folding them in with the zero exit codes made --dry-run
		# report "BENCH RESULT: PASS" against hosts never contacted.
		awk -F, -v non="$NON_MATRIX_SCENARIOS" '
			NR>1 && $1 !~ non { n++; if ($3 == "DRYRUN") d++; else if ($3 != "0") f++ }
			END {
				if (n == 0)      printf "SKIPPED\tnothing ran"
				else if (f > 0)  printf "FAIL\t%d of %d vmsync runs exited non-zero", f, n
				else if (d == n) printf "SKIPPED\t%d command lines printed, nothing executed", n
				else             printf "PASS\t%d vmsync runs, all exited 0", n
			}' "$CSV"
		return 0
	fi
	# A `stood-down` row counted apart from the rest, because a stage that gave
	# up is not a stage that passed. Stage 22 reported "PASS -- 1 checks passed,
	# 1 skipped" after answering none of its seven questions: it had got as far
	# as its first check, then stopped, and p>0 && s>0 landed in the PASS
	# branch. Such a row reads SKIPPED whatever passed before it, with the count
	# kept so the detail still says how far it got.
	#
	# A distinct phase, not `precondition`, because the two are not the same
	# event: stage 21 writes a precondition SKIP when ONE HALF of it cannot run
	# and then goes on to pass the other half, and that run is a pass. Only a
	# row written on the way out counts here.
	awk -F, -v pat="$(stage_pattern "$stage")" '
		NR>1 && $1 ~ pat {
			if ($2 == "stood-down" && $9 ~ /^SKIP/) stood_down++
			if      ($9 ~ /^FAIL/) f++
			else if ($9 ~ /^PASS/) p++
			else if ($9 ~ /^SKIP/) s++
			else if ($9 ~ /^N\/A/) na++
		}
		END {
			# Reported, never folded into the pass or skip counts. A check
			# that does not apply is not a check that passed, and it is not
			# one anybody needs to chase either -- but it has to be in the
			# arithmetic, because the whole reason these rows exist is that a
			# verdict which silently covers fourteen of fifteen checks reads
			# exactly like one that covers all fourteen there are.
			na_note = (na > 0) ? sprintf(", %d not applicable", na) : ""
			if (f > 0)                  printf "FAIL\t%d of %d checks failed%s", f, f+p, na_note
			else if (stood_down > 0)    printf "SKIPPED\tstood down after %d check(s) passed", p
			else if (p > 0 && s > 0)    printf "PASS\t%d checks passed, %d skipped%s", p, s, na_note
			else if (p > 0)             printf "PASS\t%d checks passed%s", p, na_note
			else if (s > 0)             printf "SKIPPED\t%d checks skipped%s", s, na_note
			else if (na > 0)            printf "SKIPPED\tnothing graded here, %d checks not applicable", na
			else                        printf "SKIPPED\tnothing recorded"
		}' "$CSV"
}

# announce_stage_verdict logs one stage's outcome as a banner.
#
# A banner because the thing being answered is "did that work", and a run
# emits hundreds of lines -- an outcome on one indistinguishable line among
# them is one nobody finds without searching for it.
announce_stage_verdict() {
	local stage="$1" rc="${2:-0}" verdict status detail
	verdict="$(stage_verdict "$stage")"
	status="${verdict%%	*}"
	detail="${verdict#*	}"

	# A stage that exited non-zero is a FAIL whatever its recorded checks
	# say, because it stopped before it could record the rest of them. The
	# checks it did record stay in the detail, so the banner reports both
	# what it found and that there was more it never got to.
	if [ "$rc" != 0 ]; then
		detail="stage exited with status $rc before finishing (recorded so far: $detail)"
		status=FAIL
	fi

	RAN_STAGES+=("$stage")
	RAN_VERDICTS+=("$status")
	RAN_DETAILS+=("$detail")

	log "------------------------------------------------------------"
	case "$status" in
	FAIL) warn "  stage $stage: FAIL -- $detail" ;;
	PASS) log "  stage $stage: PASS -- $detail" ;;
	*) log "  stage $stage: SKIPPED -- $detail" ;;
	esac
	log "------------------------------------------------------------"
}

RAN_STAGES=()
RAN_VERDICTS=()
RAN_DETAILS=()

# overall_verdict -> FAIL, PASS or NOTHING VERIFIED.
#
# One function so the banner, the report and the exit status cannot disagree
# about whether the run worked.
#
# Three states, not two, because a run where every stage skipped -- a dry
# run, or a config missing the binaries the opt-in stages need -- has proven
# nothing, and calling that PASS is the same false reassurance as a stage
# reporting "all assertions passed" when it ran none.
overall_verdict() {
	local i passed=no
	for i in "${!RAN_STAGES[@]}"; do
		case "${RAN_VERDICTS[$i]}" in
		FAIL)
			printf 'FAIL'
			return 0
			;;
		PASS) passed=yes ;;
		esac
	done
	if [ "$passed" = yes ]; then
		printf 'PASS'
	else
		printf 'NOTHING VERIFIED'
	fi
}

# final_verdict prints the run's overall outcome and returns 0 only if every
# stage that ran passed or was skipped.
#
# A run that ends without saying whether it worked is one whose result gets
# decided by whoever scrolls furthest, so this is the last thing printed --
# after the report, which is long.
final_verdict() {
	local i status overall
	overall="$(overall_verdict)"

	log "============================================================"
	case "$overall" in
	FAIL) warn "  BENCH RESULT: FAIL" ;;
	PASS) log "  BENCH RESULT: PASS" ;;
	*) warn "  BENCH RESULT: NOTHING VERIFIED -- every stage skipped, so this run proves nothing" ;;
	esac
	log "============================================================"
	for i in "${!RAN_STAGES[@]}"; do
		status="${RAN_VERDICTS[$i]}"
		printf '    %-12s %-8s %s\n' "${RAN_STAGES[$i]}" "$status" "${RAN_DETAILS[$i]}"
	done
	log "============================================================"
	log "results: $RUN_DIR"

	# FAIL is always non-zero. "Nothing verified" is non-zero too in a real
	# run -- being asked for stages and proving none of them is a problem,
	# usually a config one -- but not in a dry run, where verifying nothing
	# is the entire point and failing would make --dry-run useless as a
	# syntax check.
	case "$overall" in
	FAIL) return 1 ;;
	PASS) return 0 ;;
	*) [ "$DRY_RUN" = yes ] ;;
	esac
}

# --- report ------------------------------------------------------------------

# REPORT_AWK -- the functions every table in the report shares.
#
# One copy, prepended to each section's program, because the three questions a
# reader asks of any row are the same: did it pass, what does the detail say,
# and which log do I open. Answering them differently per table is how the
# report came to show a bare exit code in some places and a PASS/FAIL token in
# others, with no log named anywhere.
#
# verdict(notes): every stage writes its result as a leading PASS/FAIL/SKIP
# token in the notes column, so that token IS the verdict and does not have to
# be inferred from an exit code -- just as well, because a row that exits 1 is
# a PASS wherever a refusal is the thing under test.
#
# detail(notes): the same string with that token removed, so the verdict is not
# repeated in the prose beside it.
#
# runlog(scenario, phase, wall): the log holding that row's evidence, named
# relative to logs/. A `<phase>-result` row is an assertion ABOUT the run in
# `<phase>`, so it points at that run's log -- which is the case that sent the
# reader hunting: "mismatch-result | FAIL overlay leaked on refusal" named no
# file at all, and the evidence was in checksum.mismatch.log. A row that never
# ran a vmsync (no wall time, no -result suffix) gets nothing rather than a
# guess at a filename that does not exist.
#
# A name runlog() computes is a GUESS until it is checked against the logs that
# actually exist, and four different things made that guess wrong: stage 4
# recorded during-result/after-result for runs named during-snapshot and
# after-snapshot, stage 8 recorded <mode>-result while it verifies in
# <mode>-verify, stage 18 recorded sync-result for a run whose phase is
# baseline, and a --dry-run writes no log at all while recording a wall time of
# 0, which is not empty. All four named a file that was never written. The three
# phase names are fixed at their source; BENCH_LOG_INDEX, written by
# generate_report, is what keeps the next one from reaching the reader: it lists
# the logs present, and a computed name absent from it is dropped rather than
# printed. Which also means a stage may rename a run phase without the report
# starting to lie about it.
REPORT_AWK='
function load_logs(    f, rc, l) {
        if (LOGS_TRIED) return
        LOGS_TRIED = 1
        f = ENVIRON["BENCH_LOG_INDEX"]
        if (f == "") return
        rc = (getline l < f)
        if (rc < 0) return
        LOGS_INDEXED = 1
        while (rc > 0) { LOGS[l] = 1; rc = (getline l < f) }
        close(f)
}
function verdict(n) {
        if (n ~ /^PASS/) return "**PASS**"
        if (n ~ /^FAIL/) return "**FAIL**"
        if (n ~ /^SKIP/) return "_skipped_"
        if (n ~ /^INFO/) return "_info_"
        return ""
}
function detail(n) {
        sub(/^(PASS|FAIL|SKIPPED|SKIP|INFO)[ ]?/, "", n)
        return n
}
function runlog(sc, ph, wall,    base, isres, name) {
        base = ph
        isres = sub(/-result$/, "", base)
        if (sc == "" || base == "") return ""
        if (!isres && wall == "") return ""
        name = sc "." base ".log"
        load_logs()
        if (LOGS_INDEXED && !(name in LOGS)) return ""
        return name
}
'

# section_no_rows_note STAGE_KEY OPT_IN -- the line a report section prints when
# it found no rows of its own in results.csv.
#
# Two very different situations look identical from the CSV: a stage nobody
# asked for, and a stage that WAS asked for and then wrote no row at all.
# Printing "not run" for the second is a lie, and it hides the more interesting
# of the two -- a stage that returned before its first assertion, which is
# exactly the case a reader would want to chase. RAN_STAGES is what the summary
# table above is built from, so it is the authority on what was selected.
#
# STAGE_KEY is the --stages key (matrix, verify, reinit, snapshot, ...), NOT the
# CSV scenario key: four sections cover scenarios whose names differ from the
# stage that writes them (verify -> verify-*, reinit -> reinit-after-failures,
# snapshot -> ext-snapshot, define -> define-*).
section_no_rows_note() {
	local key="$1" optin="$2" s
	for s in ${RAN_STAGES[@]+"${RAN_STAGES[@]}"}; do
		[ "$s" = "$key" ] || continue
		echo "_**ran but recorded nothing**: stage $(stage_number "$key") was selected and left no row in \`results.csv\`, so it returned before its first assertion. Its own output is in the bench log, not under \`logs/\`._"
		return 0
	done
	echo "_not run ($optin)_"
}

generate_report() {
        local report="$RUN_DIR/report.md" i
        # The list of logs that actually exist, for runlog(). The log column
        # tells the reader which file to open, so a name it cannot back with a
        # file is worse than an empty cell: it sends them looking for something
        # that was never written. Built here rather than in awk because only
        # the shell can list a directory, and read once per awk program.
        local log_index="$RUN_DIR/.log-index"
        ( cd "$RUN_DIR/logs" 2>/dev/null && ls -1 ) >"$log_index" 2>/dev/null || : >"$log_index"
        export BENCH_LOG_INDEX="$log_index"
        {
                # The verdict is ON the first line, not under a heading below
                # it, so `head -1 report.md` answers the only question most
                # readings ask. It was three lines down, which is three lines
                # too many when the report is 500 long.
                echo "# vmsync benchmark report: **$(overall_verdict)**"
                echo
                # Numbered AND sorted by that number, so a row here can be
                # found in the sections below. Neither came free: the keys are
                # not in stage-number order (checksum is 13, wedge 12, invert
                # 11), and the rows arrive in EXECUTION order, which for a
                # partial run is whatever order --stages happened to name.
                echo "| result | # | stage | detail |"
                echo "|---|---|---|---|"
                for i in "${!RAN_STAGES[@]}"; do
                        # A numeric sort key, stripped again below. An unknown
                        # stage sorts last rather than breaking the %d.
                        local num
                        num="$(stage_number "${RAN_STAGES[$i]}")"
                        case "$num" in
                        ''|*[!0-9]*) num=999 ;;
                        esac
                        # Rendered like the verdicts in the per-stage tables
                        # below, so a failure is as visible here as it is there.
                        # The raw value stays in results.csv.
                        local vd
                        case "${RAN_VERDICTS[$i]}" in
                        PASS*) vd='**PASS**' ;;
                        FAIL*) vd='**FAIL**' ;;
                        SKIP*) vd='_skipped_' ;;
                        *) vd="${RAN_VERDICTS[$i]}" ;;
                        esac
                        printf '%03d\t| %s | %s | %s | %s |\n' \
                                "$num" "$vd" "$(stage_number "${RAN_STAGES[$i]}")" \
                                "${RAN_STAGES[$i]}" "${RAN_DETAILS[$i]}"
                done | sort -n | cut -f2-
                echo
                echo "- Run: $RUN_ID"
                echo "- Harness: $BENCH_IDENT"
                echo "- Source: $SOURCE_DOMAIN @ $SOURCE_URI"
                echo "- Target: $TARGET_DOMAIN @ $TARGET_URI"
                echo "- Dry run: $DRY_RUN"
                echo
                echo "## Stage 1: transport matrix"
                echo
                # A verdict per RUN, which is the one table where the exit code
                # really is the verdict: the matrix asserts nothing beyond "this
                # transport combination completed", so exit 0 is a pass and
                # anything else is not. The summary said "7 of 532 runs exited
                # non-zero" and the table gave no way to find which seven.
                # Captured first so the header is printed only when there is
                # something under it: a table of nothing but column names
                # reads as "this ran and found nothing", which is not the
                # same as "this did not run". Capturing also keeps the row
                # filter in ONE place -- a guard with its own copy drifts.
                # Excludes Stage 2/3's own scenario names explicitly -- phase names
                # ("full", "incremental") are only unique WITHIN Stage 1; Stage 2's
                # baseline run also uses phase "full" and would otherwise leak into
                # this table too.
                local matrix_rows
                matrix_rows="$(awk -F, "$REPORT_AWK"'NR>1 && ($2=="full" || $2=="incremental") && $1 !~ /^verify-/ && $1 != "reinit-after-failures" {
                        mib = ($5+0) / 1048576
                        secs = $4+0
                        thr = (secs>0) ? mib/secs : 0
                        printf "| %s | %s | %s | %s | %s | %.1f | %.2f | %s |\n", \
                                ($3=="0" ? "**PASS**" : "**FAIL**"), $1, $2, $3, $4, mib, thr, runlog($1, $2, $4)
                }' "$CSV")"
                if [ -n "$matrix_rows" ]; then
                        echo "| result | scenario | phase | exit | wall (s) | transferred (MiB) | throughput (MiB/s) | log |"
                        echo "|---|---|---|---|---|---|---|---|"
                        printf '%s\n' "$matrix_rows"
                else
                        section_no_rows_note matrix "it is a default stage, so this means \`--stages\` named something else"
                fi
                echo
                echo "## Stage 2: verify + tamper detection"
                echo
                # Captured first so the header is printed only when there is
                # something under it: a table of nothing but column names
                # reads as "this ran and found nothing", which is not the
                # same as "this did not run". Capturing also keeps the row
                # filter in ONE place -- a guard with its own copy drifts.
                # Kept in step with stage_pattern's "verify" entry by hand:
                # a sub-test missing here is not an error anywhere, it just
                # silently drops out of the report while still counting
                # toward the stage verdict -- which is how the cross-check
                # and clean-oracle rows went unlisted when they were added.
                local verify_rows
                verify_rows="$(awk -F, "$REPORT_AWK"'NR>1 && $1 ~ /^verify-(guard|baseline|fast|full|qemu-img|fast-bytes|full-bytes|cross|oracle|precondition)/ { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s | %s |\n", verdict($9), $1, ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV")"
                if [ -n "$verify_rows" ]; then
                        echo "| result | mode | phase | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|---|"
                        printf '%s\n' "$verify_rows"
                else
                        section_no_rows_note verify "it is a default stage, so this means \`--stages\` named something else"
                fi
                echo
                echo "## Stage 3: reinit-after-failures"
                echo
                if awk -F, 'NR>1 && $1=="reinit-after-failures" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="reinit-after-failures" { printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), $2, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note reinit "opt in with \`--stages reinit\`; it fails $REINIT_AFTER_FAILURES_N syncs in a row and then checks that a -reinit forces a full resync and clears the incomplete marker"
                fi
                echo
                echo "## Stage 4: external snapshot lifecycle"
                echo
                # Captured first so the header is printed only when there is
                # something under it: a table of nothing but column names
                # reads as "this ran and found nothing", which is not the
                # same as "this did not run". Capturing also keeps the row
                # filter in ONE place -- a guard with its own copy drifts.
                local snapshot_rows
                snapshot_rows="$(awk -F, "$REPORT_AWK"'NR>1 && $1=="ext-snapshot" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV")"
                if [ -n "$snapshot_rows" ]; then
                        echo "| result | phase | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        printf '%s\n' "$snapshot_rows"
                else
                        section_no_rows_note snapshot "it is a default stage, so this means \`--stages\` named something else"
                fi
                echo
                echo "## Stage 5: DefineDomain redefine/rollback coverage"
                echo
                # Captured first so the header is printed only when there is
                # something under it: a table of nothing but column names
                # reads as "this ran and found nothing", which is not the
                # same as "this did not run". Capturing also keeps the row
                # filter in ONE place -- a guard with its own copy drifts.
                local define_rows
                define_rows="$(awk -F, "$REPORT_AWK"'NR>1 && ($1=="define-uuid-collision" || $1=="define-rollback" || $1=="define-metadata" || $1=="define-snapshot" || $1=="define-precondition") { printf "| %s | %s | %s | %s | %s | %s | %s |\n", verdict($9), $1, $2, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV")"
                if [ -n "$define_rows" ]; then
                        echo "| result | test | phase | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|---|"
                        printf '%s\n' "$define_rows"
                else
                        section_no_rows_note define "opt in with \`--stages define\`; it exercises DefineDomain directly -- uuid collisions, rollback on a bad redefine, metadata round-tripping, and a snapshot on the replica, which has to be refused before anything is copied"
                fi
                echo
                echo "## Stage 6: failover, fencing, and the way back"
                echo
                # One row per assertion, in the same table as every other stage.
                # This was a bullet list, which had no room for the exit code or
                # the log name: a failure named a check and nothing else.
                #
                # Unlike the list, the table does NOT drop the ordinary run rows
                # (baseline, resync, ...) that run_vmsync writes. Those rows are
                # the only place failover.<phase>.log is named, and they are the
                # files to open when an assertion here fails. The list had to
                # exclude them because a row with no PASS/FAIL in its notes
                # printed as "- **PASS** -- baseline", reporting a run as a
                # passing test; in a table the same row shows an empty result
                # cell beside its wall time and its log, which is what it is.
                # The counter below still counts assertions only.
                if awk -F, 'NR>1 && $1=="failover" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="failover" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                        echo
                        awk -F, 'NR>1 && $1=="failover" && $9 ~ /^(PASS|FAIL|SKIP)/ {
                                        if ($9 ~ /^FAIL/) f++; else if ($9 ~ /^SKIP/) s++; else p++
                                }
                                END {
                                        if (f)      printf "**%d failover assertion(s) failed.**\n", f
                                        else if (p) printf "All %d failover assertion(s) passed.\n", p
                                        else        printf "_No assertion was recorded (%d skipped)._\n", s
                                }' "$CSV"
                else
                        section_no_rows_note failover "opt in with \`--stages failover\`"
                fi
                echo
                echo "## Stage 7: fencing end to end, with real agents"
                echo
                # A table, for the reasons given under stage 6: the run rows
                # carry the fence-agent.<phase>.log names, and an assertion that
                # fails here is read together with the run it came from.
                if awk -F, 'NR>1 && $1=="fence-agent" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="fence-agent" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                        echo
                        awk -F, 'NR>1 && $1=="fence-agent" && $9 ~ /^(PASS|FAIL|SKIP)/ {
                                        if ($9 ~ /^FAIL/) f++; else if ($9 ~ /^SKIP/) s++; else p++
                                }
                                END {
                                        if (f)      printf "**%d fencing assertion(s) failed.**\n", f
                                        else if (p) printf "All %d fencing assertion(s) passed.\n", p
                                        else        printf "_No assertion was recorded (%d skipped)._\n", s
                                }' "$CSV"
                else
                        section_no_rows_note fence-agent "opt in with \`--stages fence-agent\`; it stops the source VM"
                fi
                echo
                echo "## Stage 8: verify after a long incremental chain"
                echo
                if awk -F, 'NR>1 && $1=="verify-long" { found=1 } END { exit !found }' "$CSV"; then
                        echo "Tamper placement: $TAMPER_MODE${TAMPER_MODE:+, seed \`$TAMPER_SEED\`}"
                        echo
                        echo "| result | phase | exit | wall (s) | transferred (MiB) | detail | log |"
                        echo "|---|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="verify-long" {
                                mib = ($5+0) / 1048576
                                printf "| %s | %s | %s | %s | %.1f | %s | %s |\n", \
                                        verdict($9), $2, $3, $4, mib, detail($9), runlog($1,$2,$4)
                        }' "$CSV"
                else
                        section_no_rows_note verify-long "opt in with \`--stages verify-long\`; it builds a $VERIFY_LONG_COPIES-deep chain per mode"
                fi
                echo
                echo "## Stage 9: retention (restore points on the target)"
                echo
                if awk -F, 'NR>1 && $1=="retention" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | detail | log |"
                        echo "|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="retention" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note retention "opt in with \`--stages retention\`; needs a reflink-capable target filesystem"
                fi
                echo
                echo "## Stage 10: -restore-restore-point"
                echo
                if awk -F, 'NR>1 && $1=="restore" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="restore" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note restore "opt in with \`--stages restore\`; it rolls the replica back to a restore point, so it needs a reflink-capable target filesystem and a resolvable target disk path"
                fi
                echo
                echo "## Stage 11: -invert direction reversal"
                echo
                if awk -F, 'NR>1 && $1=="invert" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="invert" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note invert "opt in with \`--stages invert\`; it reverses the pair's direction and checks both ends swapped roles, and needs TARGET_VMSYNC_BIN set and a shut-off target"
                fi
                echo
                echo "## Stage 12: a failed run must not wedge the next one"
                echo
                if awk -F, 'NR>1 && $1=="wedge" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="wedge" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note wedge "opt in with \`--stages wedge\`; it fails a sync deliberately and then checks the next one still works, and needs a running source with guest exec so the failing run has real writes to copy"
                fi
                echo
                echo "## Stage 13: pre-commit integrity check"
                echo
                if awk -F, 'NR>1 && $1=="checksum" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="checksum" { printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), $2, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note checksum "opt in with \`--stages checksum\`; sub-test 13b deliberately fails a sync, and all four temporarily install helper shims on the target"
                fi
                echo
                echo "## Stage 14: a verification failure outliving its run"
                echo
                # Exact match on the scenario, so this cannot pick up stage 2's
                # or stage 8's verify- rows -- and stage 2's own awk above
                # cannot pick up these, since "failure" matches none of its
                # named sub-tests.
                if awk -F, 'NR>1 && $1=="verify-failure" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="verify-failure" { printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), $2, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note verify-failure "opt in with \`--stages verify-failure\`; it corrupts the replica, four of its six sub-tests deliberately fail a sync, and one promotes the replica and puts the role straight back"
                fi
                echo
                echo "## Stage 15: the commit barrier"
                echo
                # Same exact match as stage 14's, for the same reason. The
                # SKIP rows matter more here than in most stages: this one
                # stands down on a single-disk source, and a stage that
                # silently vanished from the report would read as a stage
                # that passed.
                if awk -F, 'NR>1 && $1=="commit-barrier" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="commit-barrier" { printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), $2, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note commit-barrier "opt in with \`--stages commit-barrier\`; one sub-test deliberately fails a sync, and it needs a source domain with two or more qcow2 disks"
                fi
                echo
                echo "## Stage 16: an interrupted rebuild"
                echo
                # Same exact match, same reason. The SKIP rows are worth as
                # much as the PASS rows here: this stage stands down without
                # TARGET_VMSYNC_BIN and again when the fault does not fire,
                # and either one vanishing from the report would read as a
                # promotion refusal that had been proven when it had not.
                if awk -F, 'NR>1 && $1=="interrupted-reinit" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="interrupted-reinit" { printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), $2, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note interrupted-reinit "opt in with \`--stages interrupted-reinit\`; it kills a rebuild on purpose, leaves the target half-written, promotes it three times and rebuilds it, and needs TARGET_VMSYNC_BIN"
                fi
                echo
                echo "## Stage 17: the action journal"
                echo
                if awk -F, 'NR>1 && $1=="journal" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="journal" { printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), $2, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note journal "it is a default stage, so this means --stages named something else"
                fi
                echo
                echo "## Stage 18: two target domains in one directory"
                echo
                if awk -F, 'NR>1 && $1=="colocated" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="colocated" { printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), $2, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note colocated "opt in with \`--stages colocated\`; it plants a second target domain's restore points beside this one's and checks that no sync, prune, staging sweep or reinit of this domain touches them, and needs TARGET_DISK_PATH set"
                fi
                echo
                echo "## Stage 19: displaced sets are reported, and reclaimed only when asked"
                echo
                if awk -F, 'NR>1 && $1=="leftovers" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="leftovers" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note leftovers "opt in with \`--stages leftovers\`; it moves a replica set aside and checks the report names it and that only \`-force-clean\` reclaims it, and needs TARGET_DISK_PATH set"
                fi
                echo
                echo "## Stage 20: a reinit refused for a running target must have destroyed nothing"
                echo
                if awk -F, 'NR>1 && $1=="reinit-order" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="reinit-order" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note reinit-order "opt in with \`--stages reinit-order\`; it starts the target and then asks for a reinit, so the refusal has to come before anything is removed, and needs the target domain to exist"
                fi
                echo
                echo "## Stage 21: a dead driver must not hold the target's lock"
                echo
                if awk -F, 'NR>1 && $1=="lock-lease" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="lock-lease" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note lock-lease "opt in with \`--stages lock-lease\`; it stops a run inside the lock with \`-test=stall-after-lock\` and checks who may break it, and needs TARGET_HOST set"
                fi
                echo
                echo "## Stage 22: PROBE -- can libvirt remove an orphaned bitmap on a LIVE domain?"
                echo
                if awk -F, 'NR>1 && $1=="redefine-probe" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="redefine-probe" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                        echo
                        echo "This stage asks libvirt a question rather than testing vmsync, so read its"
                        echo "rows as the platform's answer on this host and build: a FAIL here is a"
                        echo "libvirt limitation stage 23 then has to work around, not a vmsync defect."
                else
                        section_no_rows_note redefine-probe "opt in with \`--stages redefine-probe\`; it needs SOURCE_HOST and TAMPER_DISK_DEV set and a running source, since it asks what libvirt will do to a live domain"
                fi
                echo
                echo "## Stage 23: -reinit must clear an orphaned bitmap on a RUNNING source"
                echo
                if awk -F, 'NR>1 && $1=="reinit-orphan" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="reinit-orphan" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note reinit-orphan "opt in with \`--stages reinit-orphan\`; it leaves a bitmap behind with no checkpoint and checks a reinit clears it without stopping the source, and needs SOURCE_HOST and TAMPER_DISK_DEV set"
                fi
                echo
                echo "## Stage 24: target commands must be supervised, bounded and audible"
                echo
                if awk -F, 'NR>1 && $1=="supervise" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="supervise" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note supervise "opt in with \`--stages supervise\`; it replaces one target command with one that cannot finish, so a sync fails on purpose, and it waits a full reporting interval to catch a liveness line"
                fi
                echo
                echo "## Stage 25: the exclude metadata field"
                echo
                if awk -F, 'NR>1 && $1=="exclude" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="exclude" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note exclude "opt in with \`--stages exclude\`; it sets the field with virsh the way an operator would, then checks that vmsync's own reader agrees with what virsh wrote, that a sync is refused and names the field, that the refusal is not counted as a sync failure, and that removing the field lifts it again. Needs a shut-off target and a source that has synced at least once"
                fi
                echo
                echo "## Stage 26: a rebuilt chain is a new generation, and the old one's leftovers are reported"
                echo
                if awk -F, 'NR>1 && $1=="generation" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="generation" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note generation "opt in with \`--stages generation\`; it plants a dead generation's bitmap and checks that an ordinary sync reports it, leaves it alone, and refuses an incremental whose target records another generation. Needs SOURCE_HOST and TAMPER_DISK_DEV set"
                fi
                echo
                echo "## Stage 27: PROBE -- can vmsync ask qemu for its bitmap list, and what does it cost?"
                echo
                if awk -F, 'NR>1 && $1=="qmp-census" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="qmp-census" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                        echo
                        echo "Read the rows as the platform's answer on this host and build: a FAIL here is"
                        echo "this libvirt and this qemu answering differently from the host the bitmap"
                        echo "census was measured on, not a vmsync defect. It plants nothing."
                else
                        section_no_rows_note qmp-census "opt in with \`--stages qmp-census\`; it asks qemu directly for the source's dirty-bitmap list and compares that against the qcow2 directory, and needs SOURCE_HOST and TAMPER_DISK_DEV set and a running source"
                fi
                echo
                echo "## Stage 28: a disk vmsync cannot replicate is refused, not skipped"
                echo
                if awk -F, 'NR>1 && $1=="ignore-disk" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="ignore-disk" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note ignore-disk "opt in with \`--stages ignore-disk\`; it attaches a RAW disk to the source domain, proves the sync is refused for it, then proves -ignore-disk and -drop-disk each let the run through with the replica's definition saying the right thing. Needs SOURCE_HOST and a shut-off target"
                fi

                echo
                echo "## Stage 29: a target with no vmsync-bridge-helper"
                echo
                if awk -F, 'NR>1 && $1=="no-helper" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="no-helper" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note no-helper "opt in with \`--stages no-helper\`; it points -bridge-helper-path at nothing and proves the refusal names its own way past, that -no-checksum then syncs and can be continued, that both degradations are announced, and that -no-checksum does NOT silence supervision on a target that does have the helper. Needs TARGET_HOST and a shut-off target"
                fi

                echo
                echo "## Stage 30: whose backup job is it"
                echo
                if awk -F, 'NR>1 && $1=="source-job" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="source-job" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note source-job "opt in with \`--stages source-job\`; it starts backup jobs on the source as another tool, as a vmsync on another machine and as a dead vmsync on this one, and proves vmsync only ever aborts the last. It then plants another tool's checkpoint between two of vmsync's and proves the next sync gets past it. Needs SOURCE_HOST and TAMPER_DISK_DEV, a running source and a shut-off target"
                fi

                echo
                echo "## Stage 31: the source relay is still there for the verify"
                echo
                if awk -F, 'NR>1 && $1=="relay-keepalive" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="relay-keepalive" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note relay-keepalive "opt in with \`--stages relay-keepalive\`; it reaches the source over ssh so that vmsync runs a relay there, makes the wait before the verify longer than that relay's idle lease, and proves the verify still reaches the source, once without -use-ssh and once with it, for every disk of the domain. It needs SOURCE_SSH_URI in bench.conf unless SOURCE_URI is an ssh one, and takes about three minutes a run"
                fi

                echo
                echo "## Stage 32: a guest is frozen for the start of its backup, and no longer"
                echo
                if awk -F, 'NR>1 && $1=="frozen-start" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="frozen-start" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note frozen-start "opt in with \`--stages frozen-start\`; it holds a run still right after its backup start to see that the job is running and the guest thawed, then makes a start that libvirt accepted look refused, keeps one from returning, makes a freeze slower than -freeze-timeout, and keeps a freeze's answer back, and proves each time that the guest is given back, that no job and no checkpoint of that run stay on the source, and that the next sync is incremental. The checks about the thaw need a guest with an agent, and it takes about two minutes in all"
                fi
                echo
                echo "## Stage 33: a stop signal ends a run through its cleanup"
                echo
                if awk -F, 'NR>1 && $1=="stop-signal" { found=1 } END { exit !found }' "$CSV"; then
                        echo "| result | check | exit | wall (s) | detail | log |"
                        echo "|---|---|---|---|---|---|"
                        awk -F, "$REPORT_AWK"'NR>1 && $1=="stop-signal" { ph = $2; gsub(/_/, " ", ph); printf "| %s | %s | %s | %s | %s | %s |\n", verdict($9), ph, $3, $4, detail($9), runlog($1,$2,$4) }' "$CSV"
                else
                        section_no_rows_note stop-signal "opt in with \`--stages stop-signal\`; it sends a run two stop signals with its backup job open and with its guest frozen, to see that the run still ends through its cleanup, then five to see that the fifth ends it at once, and one right when the last disk is complete, to see that a checkpoint the cleanup removed is not recorded on the replica. Then it kills a run while it commits, to see that the next sync finishes that commit from the delta files the run left, and that a sync started while such a commit still writes stands down. It kills a second one and removes its delta files, to see that the next sync refuses and that a rebuild repairs the replica. Last it rebuilds once more with a file named like a delta file beside a disk, to see that a rebuild which sets the disk aside sets that file aside under the disk's name."
                fi
                echo
                echo "Full machine-readable data: \`results.csv\`. Per-run logs: \`logs/\`. Raw prometheus textfiles: \`prom/\`."
        } >"$report"
        # Only the report reads it, and a stale one left in the run directory
        # would be read by the next regeneration.
        rm -f "$log_index"
        unset BENCH_LOG_INDEX
        log "report written to $report"
        cat "$report"
        return 0
}

# --- main --------------------------------------------------------------------

preflight

# The two keywords expand HERE, once, so everything downstream -- the dispatch
# below, the report, the verdict, stage_number -- only ever sees a plain list
# of stage names and needs no special case for them.
#
# all-but-matrix earns its own name because the transport matrix is not like
# the others: 532 runs and the better part of an hour, and what it produces is
# a performance table rather than a correctness verdict. "Everything that can
# actually fail" is the common thing to want, and spelling out twenty-two
# names to get it invites a typo that silently drops a stage -- `--stages trol`
# at least refuses, but a list missing one entry runs happily and proves less
# than it looks like it did.
#
# Matched against the WHOLE value rather than per element: these are shorthands
# for a list, not stages, so `all,verify` is not meaningful. It falls through
# to the dispatcher's refusal, which names them.
case "$STAGES" in
all) STAGES="$ALL_STAGES" ;;
# matrix is first in ALL_STAGES, so the prefix strip is the whole edit.
all-but-matrix) STAGES="${ALL_STAGES#matrix,}" ;;
esac

IFS=',' read -ra stage_list <<<"$STAGES"
# Each stage's exit status is captured rather than left to `set -e`.
#
# A stage is a bare command in this case statement, so under `set -e` a
# non-zero return from one ends the entire script on the spot -- after the
# stage has done its work, before generate_report and final_verdict, and
# without a word about which stage it was or why. A run that stops between
# "the stage finished" and "here is what it found" is the single most
# confusing thing this harness can do: everything looks like it worked, and
# then there is simply no report.
#
# So the status is caught, named, and folded into that stage's verdict. The
# report always prints.
for s in "${stage_list[@]}"; do
        stage_rc=0
        case "$s" in
        matrix) stage_matrix || stage_rc=$? ;;
        verify) stage_verify_tamper || stage_rc=$? ;;
        checksum) stage_checksum || stage_rc=$? ;;
        reinit) stage_reinit_after_failures || stage_rc=$? ;;
        snapshot) stage_external_snapshot || stage_rc=$? ;;
        define) stage_define_domain || stage_rc=$? ;;
        failover) stage_failover || stage_rc=$? ;;
        fence-agent) stage_fence_agent || stage_rc=$? ;;
        verify-long) stage_verify_long || stage_rc=$? ;;
        retention) stage_retention || stage_rc=$? ;;
        restore) stage_restore || stage_rc=$? ;;
        invert) stage_invert || stage_rc=$? ;;
        wedge) stage_wedge || stage_rc=$? ;;
        verify-failure) stage_verify_failure || stage_rc=$? ;;
        commit-barrier) stage_commit_barrier || stage_rc=$? ;;
        interrupted-reinit) stage_interrupted_reinit || stage_rc=$? ;;
        journal) stage_journal || stage_rc=$? ;;
        colocated) stage_colocated || stage_rc=$? ;;
        leftovers) stage_leftovers || stage_rc=$? ;;
        reinit-order) stage_reinit_order || stage_rc=$? ;;
        lock-lease) stage_lock_lease || stage_rc=$? ;;
        redefine-probe) stage_redefine_probe || stage_rc=$? ;;
        reinit-orphan) stage_reinit_orphan || stage_rc=$? ;;
        generation) stage_generation || stage_rc=$? ;;
        qmp-census) stage_qmp_census || stage_rc=$? ;;
        ignore-disk) stage_ignore_disk || stage_rc=$? ;;
        no-helper) stage_no_helper || stage_rc=$? ;;
        source-job) stage_source_job || stage_rc=$? ;;
        relay-keepalive) stage_relay_keepalive || stage_rc=$? ;;
        frozen-start) stage_frozen_start || stage_rc=$? ;;
        stop-signal) stage_stop_signal || stage_rc=$? ;;
        supervise) stage_supervise || stage_rc=$? ;;
        exclude) stage_exclude || stage_rc=$? ;;
        *) die "unknown stage '$s' in --stages (want one of: $ALL_STAGES -- or the shorthands 'all' and 'all-but-matrix', which stand alone rather than inside a list)" ;;
        esac
        if [ "$stage_rc" != 0 ]; then
                warn "stage $s returned exit status $stage_rc -- it did not finish cleanly. Whatever it recorded before that point is in the report below; the run continues so the remaining stages and the report still happen."
        fi
        announce_stage_verdict "$s" "$stage_rc"
done

generate_report

# Last, and it decides the exit status: a harness that always exits 0 cannot
# be used by anything that would act on the answer, and "did that run work"
# should not require reading a report to find out.
final_verdict
