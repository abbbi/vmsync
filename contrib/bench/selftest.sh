#!/bin/bash
# selftest.sh -- the bench's own verdict arithmetic, checked without hardware.
#
# Everything else in this directory needs two hypervisors. This does not: the
# functions that decide what a stage REPORTED are extracted from bench.sh
# verbatim and driven with synthetic CSVs, so the accounting can be checked on
# any machine, including before a bench run rather than after one.
#
# WHY IT EXISTS. A stage's verdict is computed by awk over the results CSV, so
# a check that returns without leaving a row does not read as skipped -- it
# simply moves the denominator. The verify stage reported "14 checks passed"
# where fifteen were intended, with the fifteenth present only as a log line no
# tooling reads, and no amount of diffing two runs could show that a check had
# stopped running. Both halves are asserted below: that an ungraded check is
# counted and named in the verdict, and that the functions which grade their
# own checks never return without recording.
#
# Usage: ./selftest.sh [path/to/bench.sh [path/to/lib/common.sh]]
# Exits non-zero if anything fails, so it can go in front of a bench run.
set -u

HERE="$(cd "$(dirname "$0")" && pwd)"
BENCH="${1:-$HERE/bench.sh}"
COMMON="${2:-$HERE/lib/common.sh}"
for f in "$BENCH" "$COMMON"; do
	[ -r "$f" ] || { echo "cannot read $f" >&2; exit 2; }
done
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# --- the real functions, extracted by name ---------------------------------
extract() {
	sed -n "/^$2() {/,/^}/p" "$1"
}
{
	echo 'log()  { :; }'
	echo 'warn() { :; }'
	extract "$COMMON" results_row
	extract "$BENCH" stage_pattern
	extract "$BENCH" stage_verdict
	# The two lists that have to agree about which stages exist: the one
	# --stages accepts, and the one that gives each stage the number its
	# report heading uses. Taken verbatim so neither can be restated here
	# and drift from bench.sh.
	grep -E '^ALL_STAGES="' "$BENCH"
	# The regex that keeps every other stage's rows out of the matrix's own
	# verdict. Taken verbatim for the same reason as ALL_STAGES: restated here
	# it would drift from the one stage_verdict actually uses.
	grep -E "^NON_MATRIX_SCENARIOS='" "$BENCH"
	extract "$BENCH" stage_number
	extract "$BENCH" ungraded_row
	extract "$BENCH" fo_check
	# The fixture builder the two planting stages share, and the one-line rule
	# that stops an unanswerable existence question reading as good news. Both
	# are driven below against stubbed virsh calls.
	extract "$BENCH" plant_orphan
	extract "$BENCH" probe_gone
	# The pipeline guard every existence check in bench.sh now goes through.
	# Tested directly rather than through a caller: what it has to get right
	# is an exit status, and the whole defect was that the status was wrong.
	extract "$BENCH" grep_q
	# The wait for a metadata field another process writes. Its one read of
	# the outside world is vmsync_meta_field, so stubbing that drives every
	# outcome -- and what it has to get right is how MANY times it reads.
	extract "$BENCH" meta_field_until
	# The two settings that used to go wrong in opposite ways: one ended the
	# run on an unbound variable, the other was read in one place and never
	# passed to vmsync at all.
	extract "$COMMON" ssh_host_cmd
	extract "$BENCH" vmsync_common_args
	extract "$BENCH" bridge_helper_path
} > "$WORK/lib.sh"
for fn in results_row stage_pattern stage_verdict fo_check; do
	grep -q "^$fn() {" "$WORK/lib.sh" || { echo "EXTRACT FAILED: $fn"; exit 2; }
done
# Optional, so this harness can be pointed at a bench.sh from before the fix
# and show which assertions the fix is carrying.
HAVE_UNGRADED=yes
grep -q '^ungraded_row() {' "$WORK/lib.sh" || HAVE_UNGRADED=no
HAVE_PLANT=yes
for fn in plant_orphan probe_gone; do
	grep -q "^$fn() {" "$WORK/lib.sh" || HAVE_PLANT=no
done
HAVE_GREPQ=yes
grep -q '^grep_q() {' "$WORK/lib.sh" || HAVE_GREPQ=no
HAVE_META_UNTIL=yes
grep -q '^meta_field_until() {' "$WORK/lib.sh" || HAVE_META_UNTIL=no
# shellcheck disable=SC1090
. "$WORK/lib.sh"

DRY_RUN=no
FAILOVER_FAILURES=0
PASS=0
FAIL=0

fresh_csv() {
	CSV="$WORK/r.csv"
	printf 'scenario,phase,exit_code,wall_seconds,transferred_bytes,compressed_bytes,disk_bytes,mode,notes\n' > "$CSV"
}

# row SCENARIO PHASE NOTE
row() { results_row "$CSV" "$1" "$2" "" "" "" "" "" "" "$3"; }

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

verdict() { stage_verdict failover | tr '\t' '|'; }

echo "=== the arithmetic ==="

# THE FINDING. Fourteen graded, one that did not apply: before this the
# fifteenth left no row and the verdict read exactly like a stage with only
# fourteen checks in it.
fresh_csv
for i in $(seq 1 14); do row failover "check_$i" PASS; done
row failover "check_15" "N/A this comparator has no plan to prune"
check "14 passed + 1 N/A accounts for all fifteen" \
	"PASS|14 checks passed, 1 not applicable" "$(verdict)"

# The control. Same fourteen, nothing inapplicable: the suffix must not appear,
# or every stage in the suite grows a meaningless clause.
fresh_csv
for i in $(seq 1 14); do row failover "check_$i" PASS; done
check "14 passed and nothing else says just that" \
	"PASS|14 checks passed" "$(verdict)"

# N/A is not a skip. A skip is something to chase; this is not.
fresh_csv
row failover one PASS
row failover two "SKIP the sentinel ownership could not be set"
row failover three "N/A no group was available"
check "skips and N/A are counted apart" \
	"PASS|1 checks passed, 1 skipped, 1 not applicable" "$(verdict)"

# N/A must stay out of the failure denominator: "1 of 2 failed" is about
# checks that were graded.
fresh_csv
row failover one "FAIL it did not"
row failover two PASS
row failover three "N/A not here"
check "N/A is not in the failed-of-total denominator" \
	"FAIL|1 of 2 checks failed, 1 not applicable" "$(verdict)"

# A stage where nothing applied is not a stage where nothing was recorded, and
# the difference is the whole point: one is a configuration, the other is a
# harness that lost its rows.
fresh_csv
row failover one "N/A nope"
row failover two "N/A nope"
check "all-N/A reads as not applicable, not as nothing recorded" \
	"SKIPPED|nothing graded here, 2 checks not applicable" "$(verdict)"

fresh_csv
check "an empty stage still reads nothing recorded" \
	"SKIPPED|nothing recorded" "$(verdict)"

# Standing down outranks everything, including the new clause: a stage that
# gave up has not got as far as having an opinion about applicability.
fresh_csv
row failover one PASS
row failover "stood-down" "SKIP no clean starting point"
row failover two "N/A not here"
check "standing down still outranks the rest" \
	"SKIPPED|stood down after 1 check(s) passed" "$(verdict)"

if [ "$HAVE_UNGRADED" = no ]; then
	echo
	echo "(ungraded_row is absent from this bench.sh, so the row-level assertions cannot run)"
	printf '%d passed, %d failed
' "$PASS" "$FAIL"
	[ "$FAIL" -eq 0 ]
	exit $?
fi

echo "=== the row itself ==="

# DIFFABILITY, which is the reason these rows exist at all. An ungraded row has
# to land in the same phase column as the graded one for the same check, or two
# runs cannot be compared on that check by name.
fresh_csv
label="every replica disk is readable by the qemu account"
sc=failover
fo_check failover "$label" 0
graded_phase="$(awk -F, 'NR==2{print $2}' "$CSV")"
fresh_csv
ungraded_row failover "$label" "N/A" "a reason"
ungraded_phase="$(awk -F, 'NR==2{print $2}' "$CSV")"
check "an ungraded row uses the same phase as fo_check's" "$graded_phase" "$ungraded_phase"
check "and that phase is the label with spaces replaced" \
	"every_replica_disk_is_readable_by_the_qemu_account" "$ungraded_phase"

# The note has to begin with the kind, because that prefix is the only thing
# stage_verdict classifies on.
fresh_csv
ungraded_row failover "some check" "N/A" "because reasons"
note="$(awk -F, 'NR==2{print $9}' "$CSV")"
check "the note begins with the kind" "N/A because reasons" "$note"

# Commas are the other way a row vanishes from the verdict, already fixed
# centrally in results_row. Asserted here because ungraded_row's reasons are
# free prose written at call sites.
fresh_csv
ungraded_row failover "a, label with commas" "N/A" "a reason, with commas"
line="$(sed -n 2p "$CSV")"
check "commas cannot shift the columns" "9" "$(awk -F, 'NR==2{print NF}' "$CSV")"
case "$line" in
*,*,*) : ;;
esac

echo "=== no silent return in a graded function ==="

# The arithmetic above cannot see whether a check function actually RECORDS
# before it gives up -- that is a property of the source, and it is the half of
# 4.15 that put the finding in the report. So it is asserted here, for the
# functions where it was broken.
#
# Deliberately scoped to a list rather than the whole file: most `return` in
# bench.sh is a helper handing a precondition failure back to a caller that
# records on its behalf (probe_reset -> "stood-down", and lib/common.sh's
# target-state guards), and failing those would be noise. Extend the list when
# a function joins the set that grades its own checks.
RECORDERS='ungraded_row|fo_check|results_row|owner_checks_ungraded'
for fn in verify_skip_checks stage_failover_disk_owner; do
	body="$(sed -n "/^$fn() {/,/^}/p" "$BENCH")"
	if [ -z "$body" ]; then
		FAIL=$((FAIL + 1))
		printf '  FAIL  %s is not in bench.sh any more; this assertion has to move with it\n' "$fn"
		continue
	fi
	# The search stops at the enclosing block's opener rather than running a
	# fixed number of lines back, because a window does not respect control
	# flow: with a plain five-line lookback, deleting the recorder from inside
	# an `if` left the check satisfied by an unrelated fo_check further up the
	# function, and two mutations survived. What has to hold is that the
	# recorder is on the path the return takes.
	bad="$(printf '%s\n' "$body" | awk -v re="$RECORDERS" '
		/^[[:space:]]*(#|$)/ { next }
		{ keep[++n] = $0; ln[n] = NR }
		/^[[:space:]]*return([[:space:]]+[0-9]+)?[[:space:]]*$/ {
			found = 0
			for (i = n - 1; i >= 1; i--) {
				if (keep[i] ~ /^[[:space:]]*(if|then|else|elif|fi|do|done|case|esac|while|for|\{|\})/) break
				if (keep[i] ~ /;[[:space:]]*(then|do)[[:space:]]*$/) break
				if (keep[i] ~ re) { found = 1; break }
			}
			if (!found) printf "line %d: %s\n", ln[n], $0
		}')"
	if [ -n "$bad" ]; then
		FAIL=$((FAIL + 1))
		printf '  FAIL  %s gives up without recording anything:\n' "$fn"
		printf '%s\n' "$bad" | sed 's/^/          /'
	else
		PASS=$((PASS + 1))
		printf '  ok    %s records on every path out\n' "$fn"
	fi
done

echo "=== the harness says what it is ==="

# A results set used to carry no record of which bench.sh produced it. The
# harness version-checks the engine on both hosts and warns on mere
# uncertainty -- "cannot tell whether the failover stages are testing the build
# you just made" -- and was the one version nothing recorded. That is not a
# cosmetic gap: commit 782a7b8 replaced stage 4e's assertion with its opposite,
# so a deployed copy from before it reports stage 4 FAIL on a healthy host, and
# nothing in the report would say which harness said so.

# Behavioural, and the only assertion here that runs the real script. --version
# exits before any config is read, so this is safe anywhere.
ident="$(bash "$BENCH" --version 2>&1)"
rc=$?
check "--version exits 0" "0" "$rc"
want_sum="$(sha256sum "$BENCH" | cut -d' ' -f1)"
want_lines="$(wc -l < "$BENCH" | tr -d ' ')"
check "--version reports this file's own sha256 and line count" \
	"bench.sh sha256:$want_sum ($want_lines lines)" "$ident"

# `bash -x ./bench.sh` HAS TO WORK, and it is behavioural rather than a grep
# because what matters is the outcome, not the spelling of the preamble.
#
# The harness folds virsh's stderr into captured output on purpose, so that a
# failure's own text reaches the caller (lib/common.sh, dom_state). xtrace also
# writes to stderr, and inside those command substitutions the two meet: the
# trace lands in the captured VALUE. dom_state then returns a transcript of
# itself instead of "shut off", and the preflight dies reporting
#
#   target domain 'x' is '+++localuri=...domstate...shutoff', expected 'shut off'
#
# which sends whoever reads it to the hypervisor to look at a domain that was
# fine. bench.sh moves the trace to a file rather than refusing to run, because
# `bash -x` is the reflex and a harness that answers it with "re-run it
# differently" has made somebody do a two-step dance for an answer it had.
#
# --version is used because it needs no config and no hosts.
traced="$(bash -x "$BENCH" --version 2>&1)"
traced_rc=$?
check "bash -x still exits 0" "0" "$traced_rc"
case "$traced" in
*"bench.sh sha256:$want_sum"*)
	PASS=$((PASS + 1))
	printf '  ok    bash -x still produces the harness identity, uncontaminated\n'
	;;
*)
	FAIL=$((FAIL + 1))
	printf '  FAIL  bash -x did not produce the identity line; the xtrace guard no longer moves the trace off stderr, so every captured virsh value will carry the trace:\n%s\n' "$traced"
	;;
esac
case "$traced" in
*"xtrace was going to stderr"*)
	PASS=$((PASS + 1))
	printf '  ok    and says where the trace went instead\n'
	;;
*)
	FAIL=$((FAIL + 1))
	printf '  FAIL  bash -x produced no word about the trace being moved; an operator reading a run with no trace in it would not know where to look\n'
	;;
esac
rm -f "${TMPDIR:-/tmp}"/vmsync-bench-xtrace.*

# Source-level, because the report and the run directory cannot be produced
# without a bench run. Both of these are a single line that is easy to drop.
if grep -A1 'echo "- Run: \$RUN_ID"' "$BENCH" | grep -q 'Harness'; then
	PASS=$((PASS + 1))
	printf '  ok    report.md names the harness beside the run\n'
else
	FAIL=$((FAIL + 1))
	printf '  FAIL  report.md does not name the harness, so a pasted report cannot be attributed to a bench.sh\n'
fi

if grep -q 'bench-ident\.txt' "$BENCH"; then
	PASS=$((PASS + 1))
	printf '  ok    the run directory keeps the harness identity in a file of its own\n'
else
	FAIL=$((FAIL + 1))
	printf '  FAIL  nothing writes bench-ident.txt, so only the report carries the identity and a later script cannot read it\n'
fi

# Ordering: the report is generated long after setup, but an edit that moved
# the assignment below its use would leave every report saying "- Harness:"
# and nothing else, which reads like a harness that declined to answer.
assign="$(grep -n '^BENCH_IDENT=' "$BENCH" | head -1 | cut -d: -f1)"
use="$(grep -n 'echo "- Harness: \$BENCH_IDENT"' "$BENCH" | head -1 | cut -d: -f1)"
if [ -n "$assign" ] && [ -n "$use" ] && [ "$assign" -lt "$use" ]; then
	PASS=$((PASS + 1))
	printf '  ok    the identity is computed before the report prints it\n'
else
	FAIL=$((FAIL + 1))
	printf '  FAIL  BENCH_IDENT is used at line %s but assigned at line %s\n' "${use:-none}" "${assign:-none}"
fi

echo
echo "=== the orphan-export sweep ==="

# WHY THIS IS HERE. kill_orphaned_target_exports aims a kill -9 at the target
# using a number read out of a pidfile, and kill -9 succeeds against any live
# pid, recycled or not. The pidfile it reads is the worst case for that: it is
# left behind by a -test=die-writing-base run that called os.Exit with nothing
# unwinding, so nobody removed it, and a later invocation against the same
# target sweeps it as root. The sweep has to prove the pid is still that export
# before it signals.
#
# The source rules run anywhere, and are written as what the sweep MUST say
# rather than as a list of wrong spellings -- a denylist only forbids the
# mistakes somebody already thought of. The behavioural half needs /proc, and
# where there is none the cases are skipped and SAID to be skipped: a green run
# that quietly omitted them is the same failure this file exists to catch.
SKIPPED=0
sweep_src="$(extract "$BENCH" kill_orphaned_target_exports)"
[ -n "$sweep_src" ] || { echo "EXTRACT FAILED: kill_orphaned_target_exports"; exit 2; }

has() { case "$2" in *"$1"*) echo yes ;; *) echo no ;; esac; }

check "the sweep matches the pid against /proc before it signals" \
	yes "$(has 'grep -qxF' "$sweep_src")"
check "the kill is aimed at a validated variable, not at a substitution" \
	yes "$(has 'kill -9 \"\$q\"' "$sweep_src")"
# Redirections apply left to right: with the input redirect first, a pid that
# has already gone makes the shell announce "No such file or directory" on the
# commonest path there is.
check "stderr is silenced before the /proc read, not after" \
	yes "$(has '2>/dev/null < ' "$sweep_src")"

if [ -r "/proc/$$/cmdline" ]; then
	SWEEPDIR="$WORK/sweep"
	REFUSED="$WORK/refused"
	REC="$WORK/rec"
	mkdir -p "$SWEEPDIR"

	# STUB_KILL, when set, is prepended to the command so a kill is RECORDED
	# instead of sent. Several pidfile contents below would otherwise be
	# catastrophic -- "-1" is every process this user owns, "0" is this
	# shell's own process group -- and the case that proves the guard refuses
	# them must not be the case that takes out the machine when it does not.
	STUB_KILL=""
	ssh_host_cmd() { shift; sh -c "${STUB_KILL}$*"; }
	warn() { printf '%s\n' "$*" >> "$REFUSED"; }
	eval "$sweep_src"

	sweep() {
		: > "$REFUSED"
		rm -f "$REC"
		TARGET_HOST=stub TARGET_DOMAIN=web01 TARGET_RUNTIME_DIR="$SWEEPDIR" \
			kill_orphaned_target_exports > /dev/null 2>&1
	}

	# MARKER as its own argv word, which is how qemu-nbd carries the operand
	# of --pid-file. Output to /dev/null because this runs inside $(...) and a
	# background child holding that pipe open never lets it return.
	spawn() {
		sh -c 'while :; do sleep 0.2; done' "$1" > /dev/null 2>&1 &
		local p=$!
		local n=0
		while [ ! -r "/proc/$p/cmdline" ] && [ "$n" -lt 60 ]; do
			n=$((n + 1)); sleep 0.05
		done
		echo "$p"
	}
	alive() { if kill -0 "$1" 2>/dev/null; then echo alive; else echo dead; fi; }

	P="$SWEEPDIR/vmsync-qemu-nbd-web01-vda.pid"
	real="$(spawn "$P")"
	printf '%s\n' "$real" > "$P"
	sweep
	sleep 0.4
	check "an export whose argv carries its pidfile path is killed" dead "$(alive "$real")"
	check "and nothing is reported when the kill went ahead" "" "$(cat "$REFUSED")"

	# THE FINDING: a live process holding the recorded number, which is what a
	# recycled pid looks like.
	P="$SWEEPDIR/vmsync-qemu-nbd-web01-vdb.pid"
	stranger="$(spawn an-unrelated-process)"
	printf '%s\n' "$stranger" > "$P"
	sweep
	sleep 0.4
	check "a stranger holding the recorded pid is left alone" alive "$(alive "$stranger")"
	check "the refusal is reported, so a sweep that did nothing cannot read as a clean one" \
		yes "$(has 'does not carry it in argv' "$(cat "$REFUSED")")"
	kill -9 "$stranger" 2>/dev/null

	STUB_KILL="kill() { printf '%s\n' \"kill \$*\" >> $REC; }; "
	for junk in "" "notanumber" "-1" "0" "1" "123 456" "4194303"; do
		P="$SWEEPDIR/vmsync-qemu-nbd-web01-junk.pid"
		printf '%s\n' "$junk" > "$P"
		sweep
		check "a pidfile holding '$junk' attempts no signal" "" "$(cat "$REC" 2>/dev/null)"
	done
	STUB_KILL=""
else
	SKIPPED=1
	printf '  SKIP  this machine has no /proc, so the sweep cannot be exercised\n'
	printf '        against real processes here; the source rules above still ran\n'
fi

echo
echo "=== the orphan planter ==="
#
# plant_orphan builds the fixture BOTH planting stages depend on (23 and 26),
# and it is the one part of them that can be exercised without hardware: it
# makes three calls and reads what comes back, so stubbing those three calls
# drives every outcome. What this cannot check is whether libvirt and qemu
# actually behave as the stubs pretend -- that is what the stages themselves
# are for, and why each failure below carries a verdict an operator can act
# on rather than a bare SKIP.
#
# WHY IT IS HERE. The six ways planting fails used to be recorded as one, "no
# orphan was produced", which names a host behaviour. A run that stood down
# because libvirt refused the create, or because an earlier run's plant was
# still there, said the same words -- so the reader went to the host with a
# question the host had not answered.
if [ "$HAVE_PLANT" = no ]; then
	printf '  SKIP  this bench.sh has no plant_orphan, so the planter cannot be driven\n'
else
	SOURCE_URI=qemu+ssh://stub/system
	SOURCE_DOMAIN=stubvm
	PROBE_NAME=vmsync-cpt-2509010000-f00d-098001
	PROBE_XML="$WORK/probe.xml"
	TRACE="$WORK/trace"

	# cp_listed consumes CP_SEQ, one exit code per call, because the real
	# answer CHANGES either side of the create and the metadata delete and a
	# single stubbed value could not express "absent, then present, then
	# absent".
	CP_SEQ=""
	CREATE_RC=0
	CREATE_OUT=""
	HOLD_RC=0

	cp_listed() {
		local next="${CP_SEQ%% *}"
		case "$CP_SEQ" in
		*" "*) CP_SEQ="${CP_SEQ#* }" ;;
		*) CP_SEQ="" ;;
		esac
		printf ' listed:%s' "${next:-1}" >> "$TRACE"
		return "${next:-1}"
	}
	# Traced to a FILE, not a variable: the create runs inside a command
	# substitution, so a shell variable written in there never comes back.
	# The two deletes are distinguished because the difference is the whole
	# fixture -- a full delete takes the bitmap with it and plants nothing.
	virsh_uri() {
		case "$*" in
		*checkpoint-create*)
			printf ' create' >> "$TRACE"
			[ -n "$CREATE_OUT" ] && printf '%s' "$CREATE_OUT"
			return "$CREATE_RC"
			;;
		*checkpoint-delete*--metadata*)
			printf ' delete-meta' >> "$TRACE"
			return 0
			;;
		*checkpoint-delete*)
			printf ' delete-full' >> "$TRACE"
			return 0
			;;
		esac
		return 0
	}
	qemu_holds_probe() {
		printf ' hold:%s' "$HOLD_RC" >> "$TRACE"
		return "$HOLD_RC"
	}

	# plant CP_SEQ CREATE_RC CREATE_OUT HOLD_RC -> sets RC, PLANT_VERDICT
	plant() {
		CP_SEQ="$1"
		CREATE_RC="$2"
		CREATE_OUT="$3"
		HOLD_RC="$4"
		: > "$TRACE"
		plant_orphan && RC=0 || RC=$?
	}
	has_text() { case "$2" in *"$1"*) echo yes ;; *) echo no ;; esac; }

	plant "0" 0 "" 0
	check "a name that is already a checkpoint is refused" 1 "$RC"
	check "and named as such" "name was already a checkpoint" "$PLANT_VERDICT"
	check "and nothing is created or deleted first" " listed:0" "$(cat "$TRACE")"

	plant "1" 1 "error: Bitmap already exists: $PROBE_NAME" 0
	check "a create refused for the bitmap is an earlier run's orphan" \
		"name was already an orphan" "$PLANT_VERDICT"
	check "and the reason says whose it is" yes \
		"$(has_text "an earlier run left behind" "$PLANT_REASON")"

	plant "1" 1 "error: internal error: unable to execute QEMU command" 0
	check "a create refused for anything else is libvirt's refusal" \
		"plant refused by libvirt" "$PLANT_VERDICT"
	check "and libvirt's own words are quoted" yes \
		"$(has_text "unable to execute QEMU command" "$PLANT_REASON")"
	check "and the command is given to run by hand" yes \
		"$(has_text "virsh -c $SOURCE_URI checkpoint-create" "$PLANT_REASON")"

	# A create that exits 0 and lists nothing is still a refused plant: the
	# exit code is not the fixture, the checkpoint is.
	plant "1 1" 0 "" 0
	check "a create that exits 0 and lists nothing is still refused" \
		"plant refused by libvirt" "$PLANT_VERDICT"

	plant "1 0 0" 0 "" 0
	check "a metadata delete that does not take is named" \
		"metadata delete did not take" "$PLANT_VERDICT"

	plant "1 0 1" 0 "" 1
	check "a host whose metadata delete removes the bitmap is named" \
		"host produces no orphan" "$PLANT_VERDICT"

	# THE DISTINCTION THIS SECTION EXISTS FOR. An oracle that could not
	# answer is not a host that produces no orphans, and reporting it as one
	# attributes a behaviour to the host that this run never observed.
	plant "1 0 1" 0 "" 2
	check "an unanswered oracle is NOT reported as no-orphan" \
		"existence probe inconclusive" "$PLANT_VERDICT"
	check "and says that a question is not an answer" yes \
		"$(has_text "not an answer" "$PLANT_REASON")"

	plant "1 0 1" 0 "" 0
	check "a planted orphan reports success" 0 "$RC"
	check "with no verdict to record" "" "$PLANT_VERDICT"
	# ONE create, and a metadata-only delete. Both stages used to ask the
	# existence oracle BEFORE creating -- and that oracle answers "the name is
	# free" by creating a checkpoint and deleting it again, so on a host whose
	# normal delete leaves the bitmap the question manufactured the very thing
	# it was asking about and the real create was then refused.
	check "planting is one create and a metadata-only delete" \
		" listed:1 create listed:0 delete-meta listed:1 hold:0" "$(cat "$TRACE")"

	# probe_gone exists to stop `! qemu_holds_probe` reading an unanswerable
	# question as good news, which four call sites did.
	for rc in 0 1 2; do
		HOLD_RC="$rc"
		probe_gone && g=gone || g=not-gone
		case "$rc" in
		1) check "probe_gone reads 1 as gone" gone "$g" ;;
		*) check "probe_gone does not read $rc as gone" not-gone "$g" ;;
		esac
	done
fi

if [ "$HAVE_GREPQ" = no ]; then
	echo "=== grep_q: NOT PRESENT in this bench.sh, pipeline cases skipped ==="
else
	echo
	echo "=== grep_q: a match must never read as a non-match ==="

	# What decides this is not how much the writer prints but whether it still
	# has a write LEFT once grep has exited. The real case had 70 bytes of
	# output in it: `virsh checkpoint-list --name` printed two checkpoints,
	# grep -q matched the first and exited, and virsh died on the second.
	#
	# So the fixture puts the match first and leaves well over a pipe buffer
	# still to come. 200000 lines is more than a megabyte against a 64 KiB
	# buffer, so the writer cannot possibly have finished and the SIGPIPE is
	# guaranteed rather than raced for. `seq 1 5000` was the first attempt and
	# was wrong for exactly this reason -- about 24 KB, it fits the buffer
	# whole, seq exits happily before grep matches, and the control below
	# reported a healthy 0 for a form that is broken in the field.
	early() { printf 'MATCH\n'; seq 1 200000; }
	late() { seq 1 200000; printf 'MATCH\n'; }

	# THE CONTROL, and it comes first deliberately. A test for a cure is
	# worthless unless the disease is present on the machine running it. If
	# this reports 0, pipelines are not dying here and every assertion below
	# would pass just as well against the broken form, proving nothing.
	#
	# pipefail is turned on inside the subshell because bench.sh sets it
	# globally (bench.sh:30) and this harness deliberately does not. Without
	# it the pipeline reports grep's own status and the bug is invisible --
	# which is why it survived in a file this one has been testing all along.
	old_rc=0; ( set -o pipefail; early | grep -q '^MATCH$' ) || old_rc=$?
	check "the bare grep -q form does fail here, so these cases mean something" 141 "$old_rc"

	# The bug itself: the match is EARLY, which is the shape that bit
	# cp_listed on 2026-11-03 -- two checkpoints, the wanted one listed first,
	# reported as absent, and stage 23 standing down over it.
	new_rc=0; ( set -o pipefail; early | grep_q '^MATCH$' ) || new_rc=$?
	check "grep_q reports an early match as a match" 0 "$new_rc"

	# The case that always worked, kept so a fix that broke it would show.
	last_rc=0; ( set -o pipefail; late | grep_q '^MATCH$' ) || last_rc=$?
	check "grep_q reports a last-line match as a match" 0 "$last_rc"

	# And absence must still be absence. A cure that answered 0 for everything
	# would pass every case above and turn every existence check in the file
	# into a tautology.
	none_rc=0; ( set -o pipefail; early | grep_q '^nope$' ) || none_rc=$?
	check "grep_q still reports a genuine absence as absence" 1 "$none_rc"

	# Flags have to survive the wrapper: the converted call sites pass -x, -E
	# and -F, and "$@" is the only reason they can.
	x_rc=0; ( set -o pipefail; early | grep_q -x 'MATCH' ) || x_rc=$?
	check "grep_q passes -x through" 0 "$x_rc"
	# The discriminating half, and the case above cannot do without it: a
	# wrapper that swallowed -x altogether would still find MATCH inside
	# XMATCHX, so "passes -x through" would pass on a wrapper that does not.
	padded() { printf 'XMATCHX\n'; seq 1 200000; }
	xs_rc=0; ( set -o pipefail; padded | grep_q -x 'MATCH' ) || xs_rc=$?
	check "grep_q -x means whole line, not substring" 1 "$xs_rc"
	e_rc=0; ( set -o pipefail; early | grep_q -E '^(MATCH|nope)$' ) || e_rc=$?
	check "grep_q passes -E through" 0 "$e_rc"
	# -F with a string that is a live regex if it is not taken literally.
	f_rc=0; ( set -o pipefail; printf '%s\n' 'a.c' 'zzz' | grep_q -F 'a.c' ) || f_rc=$?
	check "grep_q passes -F through" 0 "$f_rc"
	f2_rc=0; ( set -o pipefail; printf '%s\n' 'abc' 'zzz' | grep_q -F 'a.c' ) || f2_rc=$?
	check "grep_q -F is not quietly a regex" 1 "$f2_rc"

	# No local caller may go back to the trap. The three that remain are
	# inside quoted strings that run on the TARGET host under its own shell,
	# which has no pipefail, so they are safe where they are -- and they are
	# recognised by the escaped quoting that makes them remote.
	stray=0
	while IFS= read -r line; do
		case "$line" in
		*'\"'*|*'\$'*) continue ;;
		*'#'*'grep -q'*) continue ;;
		esac
		stray=$((stray + 1))
	done < <(grep -E '\|[[:space:]]*grep[[:space:]]+-[a-zA-Z]*q' "$BENCH" || true)
	check "no local pipeline in bench.sh still ends in a bare grep -q" 0 "$stray"
fi

echo
echo "=== bench_sync_hint belongs INSIDE a message ==="

# The hint is built with printf and returns its text; it is not a logger. Four
# stages called it as a bare statement, so its text went to stdout raw -- no
# timestamp, no "WARNING:", and glued to whatever the next log line started
# with. Observed on 2026-11-03, where stage 26's stand-down printed
#
#     exit=1 wall=3.038s mode=full transferred=0B
#      -- if that run ended in under a second ...installed there[2026-11-03 ...
#
# The other twenty-three call sites interpolate it, which is what puts it in
# the message the reader is already reading. This counts the exceptions.
bare=0
while IFS= read -r line; do
	bare=$((bare + 1))
done < <(grep -nE '^[[:space:]]*bench_sync_hint$|\{[[:space:]]*bench_sync_hint;' "$BENCH" || true)
check "no stage calls bench_sync_hint as a bare statement" 0 "$bare"

if [ "$HAVE_META_UNTIL" = no ]; then
	echo
	echo "=== meta_field_until: NOT PRESENT in this bench.sh, the wait cases are skipped ==="
else
	echo
	echo "=== meta_field_until: a field not written YET is not a field never written ==="

	# THE FINDING (stage 7, 2026-11-05). The fenced-source check read
	# replication_role once, the instant the domain went shut off, and reported
	# "got role ''" on a run whose fence had worked: vmsync writes that role
	# only after its own wait for the shutdown returns, that wait polls every
	# 2s, and this harness's polls every 5s. The empty value is what makes it
	# so misleading -- nothing on the sync path writes replication_role=source,
	# so an early read is not a stale value but an absent field, and the check
	# accused the engine of recording nothing at all.
	#
	# What has to hold is how many times it READS, which is why every case
	# below counts reads and sleeps rather than only checking the verdict.
	META_TRACE="$WORK/meta.trace"
	META_SEQ_FILE="$WORK/meta.seq"

	# One value per call, '|'-separated, because the whole point is that the
	# answer CHANGES between reads. An exhausted sequence reads empty for ever,
	# which is exactly what an absent field does.
	#
	# The remaining sequence lives in a FILE for the same reason the trace does,
	# and it is the sharper half: meta_field_until reads the field inside its
	# own command substitution, so EVERY read is a fresh subshell. A sequence
	# kept in a variable was rewound on each call, every read returned the first
	# value, and the two cases about a field arriving late could not fail.
	# shellcheck disable=SC2329 # called by the extracted meta_field_until, which shellcheck cannot follow
	vmsync_meta_field() {
		printf 'read:%s\n' "$*" >>"$META_TRACE"
		local rest next
		rest="$(cat "$META_SEQ_FILE")"
		next="${rest%%|*}"
		case "$rest" in
		*'|'*) printf '%s' "${rest#*|}" >"$META_SEQ_FILE" ;;
		*) : >"$META_SEQ_FILE" ;;
		esac
		printf '%s' "$next"
	}
	# Counted, not performed: these cases would otherwise take the wall-clock
	# time they are asserting about.
	# shellcheck disable=SC2329 # same: the extracted function is what sleeps
	sleep() { printf 'sleep:%s\n' "$1" >>"$META_TRACE"; }
	# The two refusals report through warn, so it has to be observable here --
	# the stub at the top of this file throws it away. CONF is named in one of
	# the messages.
	# shellcheck disable=SC2329 # invoked by the extracted function, not from here
	warn() { printf 'warn:%s\n' "$*" >>"$META_TRACE"; }
	# shellcheck disable=SC2034 # read by the extracted function, which names it in one message
	CONF="bench.conf"

	# Traced to a FILE because the function runs inside a command substitution
	# at its real call site and is driven the same way here -- a counter kept in
	# a shell variable is written in that subshell and never comes back.
	# drive SEQ LIMIT [WANT] -- WANT defaults to fenced, and is a parameter only
	# so the empty-WANT refusal can be driven.
	drive() {
		printf '%s' "$1" >"$META_SEQ_FILE"
		: >"$META_TRACE"
		if OUT="$(meta_field_until qemu:///system vm1 replication_role "${3-fenced}" "$2")"; then RC=0; else RC=$?; fi
		READS="$(grep -c '^read:' "$META_TRACE" || true)"
		SLEEPS="$(grep -c '^sleep:' "$META_TRACE" || true)"
		TRACE_TEXT="$(cat "$META_TRACE")"
	}

	# The ordinary case before the fix: the first read already has it.
	drive "fenced" 60
	check "a field already written is reported at once" "0 fenced" "$RC $OUT"
	check "and read exactly once, with no wait at all" "1 0" "$READS $SLEEPS"

	# THE CASE THE FIX IS FOR: absent, absent, then written.
	drive "||fenced" 60
	check "a field written two reads later is still found" "0 fenced" "$RC $OUT"
	check "at the cost of exactly two waits" "3 2" "$READS $SLEEPS"
	# The INTERVAL, not just the count. It is the other half of every budget
	# claim: the loop adds 2 to its clock per iteration, so a sleep that is not
	# 2 makes the clock and the wall disagree while every count above stays
	# right -- "60s" becomes fifteen minutes at sleep 30, or a 31-read busy
	# spin at sleep 0 that re-opens the race it was written to close.
	check "and it waits two seconds, which is what its clock counts" \
		"sleep:2 sleep:2" "$(grep '^sleep:' "$META_TRACE" | tr '\n' ' ' | sed 's/ $//')"

	# And a genuine failure has to stay a failure, or the fix turns the check
	# into a tautology that passes on an engine recording nothing.
	drive "source|source|source|source" 4
	check "a field that never becomes the wanted value fails" "1 source" "$RC $OUT"
	# Three reads and two waits, not three waits: a loop that slept on its way
	# out spent 2s per failing check for an answer it had already given up on,
	# and at LIMIT=0 it waited where it had been told not to wait at all.
	check "after reading at 0s, 2s and 4s, waiting only between them" "3 2" "$READS $SLEEPS"

	# The value it prints on failure is the LAST thing it saw, not the first:
	# a role that went to 'paused' is a different finding from one that stayed
	# absent, and the message is where that difference reaches the reader.
	drive "|paused" 2
	check "the reported value is the last one read" "1 paused" "$RC $OUT"

	# A near miss is not a match. Without this, a fix that compared prefixes
	# would pass every case above.
	drive "fence" 0
	check "a value that merely resembles the wanted one does not pass" "1 fence" "$RC $OUT"

	# LIMIT=0 is one read, not none. A caller who does not want to wait still
	# wants the answer, and a loop that tested the limit first would give none.
	drive "fenced" 0
	check "LIMIT=0 still reads once" "0 fenced 1 0" "$RC $OUT $READS $SLEEPS"

	# An absent field with no wait: the shape stage 7 used to have. It must
	# report absence rather than fail to read at all -- and it must report it
	# as EMPTY. That distinction is the whole finding: a role that is absent
	# and a role that is stale are different, and '' is the evidence of the
	# first. Anything substituted for it here ("<none>", "absent") would make
	# the two unreportable, so the printed value is asserted, not just the
	# counts. The angle brackets are what makes an empty value visible.
	drive "" 0
	check "an absent field with no wait reads empty, once" "1 <> 1 0" "$RC <$OUT> $READS $SLEEPS"

	# The three identifiers have to reach the reader, or a wait could poll the
	# wrong domain -- or the wrong field, which would read empty for ever and
	# turn every one of these waits into its full timeout.
	check "the field it polls is the one it was asked for" \
		"read:qemu:///system vm1 replication_role" "$(head -1 "$META_TRACE")"

	# --- the two things it must refuse to do --------------------------------
	#
	# Both are written as prose in the function's comment. Prose is not a
	# guard: a later caller reads the signature, not the paragraph.

	# An empty WANT would be satisfied by the first read -- including a read
	# that failed, since vmsync_meta_field discards every error -- so a check
	# resting on it would pass for ever, on any host, including one with no
	# xmllint installed.
	drive "source" 30 ""
	check "an empty WANT is refused, not matched" "2 0 0" "$RC $READS $SLEEPS"
	check "and it says what to do instead" yes \
		"$(has 'Compare before against after' "$TRACE_TEXT")"

	# A duration an operator would plausibly write. Left to the loop this
	# HANGS: `[ 0 -ge 90s ]` exits 2 every pass and an `if` reads that as a
	# budget not yet spent, so the run never reaches its report at all.
	drive "source" 90s
	check "a LIMIT that is not whole seconds reads once and does not wait" \
		"1 source 1 0" "$RC $OUT $READS $SLEEPS"
	check "and names the setting rather than the engine" yes \
		"$(has 'whole number of seconds' "$TRACE_TEXT")"
	check "and points at the file it is set in" yes "$(has 'bench.conf' "$TRACE_TEXT")"

	unset -f vmsync_meta_field sleep
	warn() { :; }
fi

# The call site, because every case above would pass just as well with stage 7
# still sampling once. This is the assertion the wait was written for: the role
# a FENCE writes, which is the only field in this file written by a process the
# harness is not waiting on.
#
# Outside the guard above deliberately. That guard exists so this harness can
# be pointed at an older bench.sh, and inside it a bench.sh with no
# meta_field_until would skip the one check that says stage 7 needs one.
#
# The 7f read of the same field is deliberately NOT a wait: it asserts that
# `virsh start` left the role alone, and polling for something that must not
# change would pass on its first read.
fence_body="$(extract "$BENCH" stage_fence_agent)"
[ -n "$fence_body" ] || { echo "EXTRACT FAILED: stage_fence_agent"; exit 2; }
# shellcheck disable=SC2016 # the needle is bench.sh's own source text: expanding $SOURCE_URI here would match nothing
check "stage 7 waits for the fenced role rather than sampling it" yes \
	"$(has 'meta_field_until "$SOURCE_URI" "$SOURCE_DOMAIN" replication_role fenced "$role_wait"' "$fence_body")"

# The BUDGET it passes, pinned to its exact text, because a wait of zero is a
# sample: LIMIT=0 is documented and tested as one read with no wait, so a
# default of 0 restores the original defect in full with every assertion above
# still green and the failure message reading "after 0s of polling".
# shellcheck disable=SC2016 # same: the needle is source text, not a value to expand
check "and the budget it passes is a real one, defaulting to the ledger wait" yes \
	"$(has 'role_wait="${FENCE_ROLE_WAIT_SECONDS:-${FENCE_LEDGER_WAIT_SECONDS:-60}}"' "$fence_body")"

# And it reports what it MEASURED, not what it asked for. The budget counts
# only the sleeping; each read is an ssh round trip on top, so a 60s budget is
# 75-105s of stage. The ledger check three lines below prints measured elapsed,
# and a reader comparing two numbers in two adjacent failure messages will take
# both for measurements.
# shellcheck disable=SC2016 # source text again: the arithmetic must reach bench.sh unexpanded
check "and reports the time it measured, as the ledger check does" yes \
	"$(has 'after $((SECONDS - role_t0))s of polling' "$fence_body")"

echo
echo "=== the two settings that failed in opposite ways ==="

# A SILENT EXIT. ssh_host_cmd built its destination as "${SSH_USER}@${host}"
# with no default, so a bench.conf omitting SSH_USER ended the run on an
# unbound variable under `set -u` -- and silently, because the first caller
# (preflight_bridge_helper) redirects this function's stderr to /dev/null, so
# the diagnostic went with it. A harness that had just printed five healthy
# preflight lines exited 1 with nothing after them.
#
# Driven with a stubbed ssh, under the same `set -u` bench.sh runs with, and
# with SSH_USER deliberately absent.
# The REAL ssh_host_cmd, re-extracted here: the orphan-export sweep section
# above replaces it with a stub that runs the command locally, and that stub is
# still in effect -- so without this the assertions below would be testing the
# sweep's fixture rather than the function.
eval "$(extract "$COMMON" ssh_host_cmd)"
sshargs=""
# shellcheck disable=SC2329 # invoked by the extracted ssh_host_cmd
ssh() { sshargs="$*"; }
(
	set -u
	unset SSH_USER SSH_KEY SSH_PORT SSH_KNOWN_HOSTS
	ssh_host_cmd target-host "test -x /x" >/dev/null 2>&1
) && u_rc=0 || u_rc=$?
check "ssh_host_cmd survives a conf with no SSH_USER" 0 "$u_rc"

# And addresses the host the way plain ssh would, rather than as "@host",
# which ssh rejects with an error of its own.
unset SSH_USER SSH_KEY SSH_PORT SSH_KNOWN_HOSTS
ssh_host_cmd target-host "test -x /x" >/dev/null 2>&1
case "$sshargs" in
*" @target-host "*) check "and does not address the host as @host" "no @host" "got @host: $sshargs" ;;
*" target-host "*) check "and does not address the host as @host" "no @host" "no @host" ;;
*) check "and does not address the host as @host" "no @host" "unexpected: $sshargs" ;;
esac

# With one set, it is used.
# shellcheck disable=SC2034 # read by the extracted ssh_host_cmd, which shellcheck cannot follow
SSH_USER=someuser
ssh_host_cmd target-host "test -x /x" >/dev/null 2>&1
case "$sshargs" in
*someuser@target-host*) check "an SSH_USER that is set is used" yes yes ;;
*) check "an SSH_USER that is set is used" yes "no: $sshargs" ;;
esac
unset SSH_USER

# bench.sh itself must still refuse an incomplete conf up front, which is what
# turns the operator's omission into a sentence rather than a survivable
# default they never chose.
# shellcheck disable=SC2016 # the needle is bench.sh's own source text, not an expansion
if grep -q '"${SSH_USER:?set in \$CONF' "$BENCH"; then
	PASS=$((PASS + 1))
	printf '  ok    bench.sh refuses a conf with no SSH_USER, by name\n'
else
	FAIL=$((FAIL + 1))
	printf '  FAIL  bench.sh no longer requires SSH_USER, so an omission is silently whoever ran the harness\n'
fi

# AN IGNORED SETTING, the same bug from the other side: TARGET_RUNTIME_DIR was
# read by the orphan-export sweep and never passed to vmsync, so a conf that
# set it was swept in one place and ignored in the other -- every sync still
# used /run/vmsync, which needs root on the target.
# shellcheck disable=SC2034 # every one of these is read by the extracted vmsync_common_args
{
	SOURCE_URI=qemu:///system
	TARGET_URI=qemu+ssh://t/system
	SOURCE_DOMAIN=src
	TARGET_DOMAIN=tgt
	TARGET_RUNTIME_DIR=/var/tmp/bench-run
}
VMSYNC_ARGS=()
vmsync_common_args
case " ${VMSYNC_ARGS[*]} " in
*" -target-runtime-dir /var/tmp/bench-run "*)
	PASS=$((PASS + 1))
	printf '  ok    TARGET_RUNTIME_DIR reaches vmsync\n'
	;;
*)
	FAIL=$((FAIL + 1))
	printf '  FAIL  TARGET_RUNTIME_DIR is set but no -target-runtime-dir reaches vmsync; every sync would use /run/vmsync while the sweep looked where the conf said:\n        %s\n' "${VMSYNC_ARGS[*]}"
	;;
esac

# Unset, vmsync is left on its own default rather than the harness asserting
# one -- so the two binaries cannot disagree about it by default.
unset TARGET_RUNTIME_DIR
VMSYNC_ARGS=()
vmsync_common_args
case " ${VMSYNC_ARGS[*]} " in
*" -target-runtime-dir "*)
	FAIL=$((FAIL + 1))
	printf '  FAIL  an unset TARGET_RUNTIME_DIR still passed -target-runtime-dir\n'
	;;
*)
	PASS=$((PASS + 1))
	printf '  ok    and an unset one leaves vmsync on its own default\n'
	;;
esac
unset -f ssh

echo
echo "=== every stage reaches the report ==="

# THE FINDING. Two independent lists decide a stage's fate, and nothing tied
# them together: ALL_STAGES says what --stages will RUN, and the "## Stage N:"
# headings inside generate_report say what report.md will PRINT. Stage 25 ran
# its dozen checks and had them graded into the summary table at the top of the
# report -- and then had no section under it, so the report went from Stage 24
# straight to Stage 26 and those rows were readable only by opening
# results.csv. It was found by a reader asking where stage 25 had gone, which
# was the only way left to find it.
#
# Source-level, because the sections cannot be produced without a bench run.
# Driven from ALL_STAGES rather than from a list written here, so a stage added
# tomorrow is covered by this without anybody remembering to add it.
unnumbered=""
unprinted=""
for s in ${ALL_STAGES//,/ }; do
	n="$(stage_number "$s")"
	case "$n" in
	'' | *[!0-9]*)
		unnumbered="$unnumbered $s"
		continue
		;;
	esac
	grep -q "echo \"## Stage $n:" "$BENCH" || unprinted="$unprinted $s($n)"
done
check "every stage in ALL_STAGES has a number of its own" "" "$unnumbered"
check "every stage in ALL_STAGES has a section in report.md" "" "$unprinted"

# AND no stage's rows may land in the MATRIX's verdict. Stage 1's verdict is
# awk over results.csv filtered by NON_MATRIX_SCENARIOS, and it is the one
# verdict that is a COUNT rather than a list of named checks -- "172 of 176
# vmsync runs exited non-zero" -- so a stage missing from that regex moves the
# denominator and nothing else in the report disagrees with it.
#
# Driven from ALL_STAGES and from each stage's OWN stage_pattern, so a stage
# added tomorrow is covered without anybody remembering this exists. The
# representative row name is the first literal alternative of that pattern:
# ^(no-helper|precondition)$ -> no-helper, ^verify-(guard|fast)$ ->
# verify-guard, ^ext-snapshot$ -> itself.
leaked=""
for s in ${ALL_STAGES//,/ }; do
	[ "$s" = matrix ] && continue
	pat="$(stage_pattern "$s")"
	[ -n "$pat" ] || continue
	row="$(printf '%s' "$pat" | sed -e 's/^\^//' -e 's/\$$//' -e 's/(\([^|)]*\)[^)]*)/\1/')"
	printf '%s\n' "$row" | grep -Eq "$NON_MATRIX_SCENARIOS" || leaked="$leaked $s($row)"
done
check "no stage's rows are counted into the matrix verdict" "" "$leaked"

# And the numbers have to be distinct, or one stage's rows print under another
# stage's heading and the check above is satisfied by the wrong section.
dups="$(for s in ${ALL_STAGES//,/ }; do
	stage_number "$s"
	echo
done | sort | uniq -d | tr '\n' ' ')"
check "no two stages claim the same number" "" "$dups"

echo
echo "=== stage 28 reads one document, and says why it stood down ==="

# THE FINDING. source_qcow_devs and source_nonqcow_devs read the LIVE
# definition, deliberately: that is the document vmsync refuses from, and a
# cleanup checked against the persistent one would report a clean fixture
# while the live domain still carried the disk. source_disk_path read the
# PERSISTENT one -- and every dev it is ever handed comes out of one of those
# two. So the pair asked which disks the live domain has and then where the
# persistent one keeps them: on a domain whose definitions agree, the same
# answer, and on one where they do not, a path for a disk that is not there.
# Its answer decides the directory the stage plants an 8M raw file in.
#
# Checked on the dumpxml invocation and not the whole function, because two of
# the three say "--inactive" in a comment explaining why they do not pass it.
crossed=""
for f in source_qcow_devs source_nonqcow_devs source_disk_path; do
	if extract "$BENCH" "$f" | grep -- dumpxml | grep -q -- --inactive; then
		crossed="$crossed $f"
	fi
done
check "stage 28's three disk readers all read the live definition" "" "$crossed"

# And a stand-down has to say what went wrong IN THE ROW. report.md is what
# survives a run; the warn is in a scrollback that a dead tmux takes with it.
# Measured the hard way: a precondition reading "could not create the raw
# file" came back from hardware with nothing in it to act on, while the attach
# branch three lines below it had carried virsh's words all along. Both are
# pinned, so the next edit cannot quietly drop either.
stage28="$(extract "$BENCH" stage_ignore_disk)"
check "the create stand-down carries qemu-img's words into the row" 1 \
	"$(printf '%s' "$stage28" | grep -c 'SKIP could not create the raw file: \$attach_err')"
check "the attach stand-down carries virsh's words into the row" 1 \
	"$(printf '%s' "$stage28" | grep -c 'SKIP could not attach the raw disk: \$attach_err')"

echo
echo "=== a failed query, and which channel carries virsh's words ==="

# THE RULE, decided by whether the function has a value to return:
#
#   dom_state and domain_uuid return theirs on STDOUT, so every caller writes
#   `v="$(f ...)"` -- a subshell. Anything they assign to a global dies with
#   it, which is why VIRSH_ERR read EMPTY at nine of the fourteen places that
#   interpolated it. Their failure text comes back in the captured value, where
#   the caller already has it.
#
#   domain_exists returns nothing on stdout and is always called bare, so the
#   global reaches the caller. It is the only function that sets VIRSH_ERR, and
#   virsh_err_is_not_found is only meaningful straight after one of its calls.
#
# TWO FAILURE MODES PINNED HERE. Blank: `${VIRSH_ERR:+: $VIRSH_ERR}` after a
# captured call, which can never produce text. Stale: VIRSH_ERR is a global
# that a captured call cannot clear either, so a message about the source could
# quote an error about the target -- asserted below by poisoning it first,
# because that one actively sends an operator to the wrong machine.
eval "$(extract "$COMMON" dom_state)"
eval "$(extract "$COMMON" domain_uuid)"
eval "$(extract "$COMMON" domain_exists)"
eval "$(extract "$COMMON" virsh_err_is_not_found)"

# Two lines each, which is what virsh really does and what makes the collapse
# load-bearing: results_row strips commas but not newlines.
VQ_NOTFOUND="error: failed to get domain 'ghost'
error: Domain not found"
VQ_AUTH="error: failed to connect to the hypervisor
error: Cannot recv data: Permission denied"
VQ_MODE=ok
VQ_ERR=""

# The error goes to STDERR, as virsh's does: dom_state folds it in with 2>&1,
# and domain_exists with `2>&1 >/dev/null`, so one stub shape serves both.
virsh_uri() {
	local _uri="$1" verb="$2"
	if [ "$VQ_MODE" != ok ]; then
		printf '%s\n' "$VQ_ERR" >&2
		return 1
	fi
	case "$verb" in
	domstate) printf ' shutoff \n' ;;
	domuuid) printf ' 4e1b-0000 \n' ;;
	*) printf 'Name: x\n' ;;
	esac
	return 0
}
vq_mode() { VQ_MODE="$1" VQ_ERR="${2-}"; }
vq_says() { case "$2" in *"$1"*) printf 'yes' ;; *) printf 'no' ;; esac; }
vq_lines() { printf '%s\n' "$1" | grep -c ''; }

vq_mode ok
VQ_RC=0
VQ_STATE="$(dom_state qemu:///x dom)" || VQ_RC=$?
check "dom_state on success: rc 0 and the state, whitespace stripped" "0/shutoff" "$VQ_RC/$VQ_STATE"

vq_mode fail "$VQ_NOTFOUND"
VQ_RC=0
VQ_STATE="$(dom_state qemu:///x dom)" || VQ_RC=$?
check "dom_state on failure: rc 1" 1 "$VQ_RC"
check "dom_state on failure: virsh's words come back in the value" yes \
	"$(vq_says "failed to get domain 'ghost'" "$VQ_STATE")"
check "dom_state on failure: collapsed to one line, so a CSV row cannot split" 1 "$(vq_lines "$VQ_STATE")"

# It must not touch VIRSH_ERR at all. That global belongs to domain_exists, and
# a captured call could not deliver it anyway -- leaving an assignment in would
# be a promise the call shape cannot keep.
VIRSH_ERR=POISON
vq_mode fail "$VQ_NOTFOUND"
VQ_STATE="$(dom_state qemu:///x dom)" || true
check "dom_state leaves VIRSH_ERR alone" POISON "$VIRSH_ERR"

# THE CROSS-CONTAMINATION, reproduced and then shown closed. A poisoned global
# read after a captured call is what put a target's error into a fatal about
# the source; building the detail from the captured value cannot do that.
VIRSH_ERR="error: failed to get domain 'the-target'"
vq_mode fail "$VQ_AUTH"
VQ_STATE="$(dom_state qemu:///x the-source)" || true
VQ_MSG="cannot query state of source domain 'the-source' via qemu:///x${VQ_STATE:+: $VQ_STATE}"
check "a failed source query does not quote the target's error" no "$(vq_says 'the-target' "$VQ_MSG")"
check "a failed source query quotes its own" yes "$(vq_says 'Permission denied' "$VQ_MSG")"

vq_mode ok
VQ_RC=0
VQ_UUID="$(domain_uuid qemu:///x dom)" || VQ_RC=$?
check "domain_uuid on success: rc 0 and the uuid" "0/4e1b-0000" "$VQ_RC/$VQ_UUID"
vq_mode fail "$VQ_NOTFOUND"
VQ_RC=0
VQ_UUID="$(domain_uuid qemu:///x dom)" || VQ_RC=$?
check "domain_uuid on failure: rc 1 and virsh's words in the value" "1/yes" \
	"$VQ_RC/$(vq_says 'Domain not found' "$VQ_UUID")"
check "domain_uuid on failure: collapsed too" 1 "$(vq_lines "$VQ_UUID")"

# domain_exists is the one where the global is correct, because it has no value
# on stdout and is never captured.
VIRSH_ERR=POISON
vq_mode ok
VQ_RC=0
domain_exists qemu:///x dom || VQ_RC=$?
check "domain_exists on success: rc 0, and it clears VIRSH_ERR" "0/" "$VQ_RC/$VIRSH_ERR"

vq_mode fail "$VQ_NOTFOUND"
VQ_RC=0
domain_exists qemu:///x dom || VQ_RC=$?
check "domain_exists on failure: rc 1, with virsh's words in VIRSH_ERR" "1/yes" \
	"$VQ_RC/$(vq_says 'Domain not found' "$VIRSH_ERR")"
# The distinction the whole function exists for: virsh writes to stderr on
# EVERY failure, so "VIRSH_ERR is non-empty" cannot tell these apart.
check "a missing domain is recognised as missing" yes "$(virsh_err_is_not_found && echo yes || echo no)"
vq_mode fail "$VQ_AUTH"
domain_exists qemu:///x dom || true
check "an auth failure is NOT read as 'does not exist'" no "$(virsh_err_is_not_found && echo yes || echo no)"

# --- the rule, pinned -------------------------------------------------------
# shellcheck disable=SC2016 # the needles are source text, not values to expand
{
	check "dom_state sets no global" no "$(has 'VIRSH_ERR=' "$(extract "$COMMON" dom_state)")"
	check "domain_uuid sets no global" no "$(has 'VIRSH_ERR=' "$(extract "$COMMON" domain_uuid)")"
	check "domain_exists is the one that does" yes "$(has 'VIRSH_ERR=' "$(extract "$COMMON" domain_exists)")"
	# The guard that makes the whole finding unrepeatable: no line may both
	# capture one of these calls and interpolate the global.
	check "no reader interpolates VIRSH_ERR after a captured call" 0 \
		"$(grep -hcE '"\$\((dom_state|domain_uuid|target_persistence)[^)]*\)".*VIRSH_ERR' "$COMMON" "$BENCH" | awk '{s+=$1} END {print s+0}')"
	check "target_persistence is never captured" 0 "$(grep -c '"\$(target_persistence)"' "$BENCH")"
	check "and it answers through a global instead" yes \
		"$(grep -q 'TARGET_PERSIST=unknown' "$BENCH" && echo yes || echo no)"
}

unset -f virsh_uri dom_state domain_uuid domain_exists virsh_err_is_not_found vq_mode vq_says vq_lines
unset VIRSH_ERR

echo
echo "=== wait_for_domain_ready: the start half of the lifecycle ==="

# The counterpart of graceful_shutdown, and the one that answers three ways.
# Exercised entirely against stubs, which is the whole reason it is testable:
# what it has to get right is an exit status and a sentence, and every input it
# reads comes through dom_state, virsh_uri or its own arguments.
#
# TWO TRAPS THIS SECTION EXISTS TO STAY OUT OF, both paid for once already:
#
# 1. dom_state is called inside `$(...)`, so a stub that walks a state sequence
#    by mutating a shell variable loses the mutation with the subshell and
#    returns its first state for ever. The probe then looks stuck when it is
#    the test that is. The cursor lives in a file, read and written with
#    builtins so the stub forks nothing.
# 2. SECONDS is a REAL timer, so the sleep stub has to ADVANCE it or the loop
#    never terminates. An unbounded version of this test wrote 40.6 GB of the
#    string "30" into a task output file and filled the volume. Hence both the
#    clock advance and the iteration cap, which aborts loudly.
#
# Timing is therefore asserted as a RANGE and the re-issue behaviour as a
# PROPERTY (periodic, not once per poll): elapsed is three seconds per stubbed
# sleep plus however long the test itself took, so exact equality on time is
# flaky by construction.
eval "$(extract "$COMMON" domain_agent_channel)"
eval "$(extract "$COMMON" wait_for_domain_ready)"

ready_idx="$WORK/ready.idx"
ready_iter="$WORK/ready.iter"
ready_cap="$WORK/ready.cap"
# What the real dom_state hands back when it cannot answer: virsh's own words,
# on stdout, because the value channel is free when there is no value. The stub
# must do the same -- one that printed nothing would leave the caller's
# normalisation untested and let a regression ship with this suite green.
READY_UNREADABLE="error: failed to get domain 'dom'"

sleep() {
	local n
	read -r n <"$ready_iter"
	n=$((n + 1))
	printf '%s' "$n" >"$ready_iter"
	SECONDS=$((SECONDS + 3))
}
dom_state() {
	local n s last
	# THE POLL COUNT AND THE CURSOR ARE DIFFERENT NUMBERS, and conflating them
	# is what stopped the brake below from ever firing: the clamp that repeats
	# the sequence's last state also pinned the stored value, so against a
	# one-state sequence the counter sat at 1 for ever. The count advances
	# unconditionally; only the array index is clamped.
	read -r n <"$ready_idx"
	printf '%s' "$((n + 1))" >"$ready_idx"
	# THE BRAKE, and it cannot live in the sleep stub: the code calls `sleep 3`
	# bare and never reads its status, so a `return 1` there stops nothing and
	# a mutation that leaves `elapsed` unadvanced loops for ever. It has to
	# force a path the loop actually leaves, so past the cap the domain reports
	# running and the ping answers -- together this function's one
	# unconditional success. The flag file carries the failure out, because
	# dom_state runs inside `$(...)`.
	if [ "$n" -gt 200 ]; then
		printf 'capped' >"$ready_cap"
		printf 'running'
		return 0
	fi
	last=$((${#READY_SEQ[@]} - 1))
	if [ "$n" -le "$last" ]; then s="${READY_SEQ[$n]}"; else s="${READY_SEQ[$last]}"; fi
	# X stands for "libvirt could not be asked at all" -- and the real function
	# prints its reason on stdout there, so this one does too.
	if [ "$s" = X ]; then
		printf '%s' "$READY_UNREADABLE"
		return 1
	fi
	printf '%s' "$s"
}
READY_CHAN_XML="<domain><devices><channel type='unix'><target type='virtio' name='org.qemu.guest_agent.0'/></channel></devices></domain>"
virsh_uri() {
	local _uri="$1" verb="$2"
	shift 2
	# PAST THE BRAKE EVERY STUB TELLS THE SAME STORY: a running domain with a
	# readable definition carrying a channel, and an agent that answers. Only
	# that combination makes wait_for_domain_ready return, so a brake that
	# forces just one of the three does not stop the loop -- which is how the
	# `unreadable` scenario kept spinning with the domain reporting running but
	# its definition still unreadable, leaving chan=2 and no exit.
	if [ -s "$ready_cap" ]; then
		case "$verb" in
		dumpxml) printf '%s' "$READY_CHAN_XML" ;;
		qemu-agent-command) READY_CALLS="$READY_CALLS ping" ;;
		*) READY_CALLS="$READY_CALLS $verb" ;;
		esac
		return 0
	fi
	case "$verb" in
	dumpxml)
		case "$READY_CHANNEL" in
		unreadable) return 1 ;;
		yes) printf '%s' "$READY_CHAN_XML" ;;
		*) printf '<domain><devices></devices></domain>' ;;
		esac
		;;
	qemu-agent-command)
		READY_CALLS="$READY_CALLS ping"
		[ "$READY_PING" = yes ] || return 1
		;;
	*) READY_CALLS="$READY_CALLS $verb" ;;
	esac
	return 0
}
warn() { READY_WARNED="$READY_WARNED|$*"; }

ready_in_range() {
	if [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; then printf 'in range'; else printf '%s' "$1"; fi
}
ready_says() {
	case "$2" in
	*"$1"*) printf 'yes' ;;
	*) printf 'no -- %s' "$2" ;;
	esac
}
ready_run() {
	# shellcheck disable=SC2206 # deliberate word splitting: the state sequence
	READY_SEQ=($1)
	READY_CHANNEL="$2" READY_PING="$3"
	READY_CALLS="" READY_WARNED=""
	printf '0' >"$ready_idx"
	printf '0' >"$ready_iter"
	: >"$ready_cap"
	SECONDS=0
	READY_RC=0
	wait_for_domain_ready qemu:///x dom "$4" "the vm" || READY_RC=$?
	READY_CALLS="${READY_CALLS# }"
	# shellcheck disable=SC2086 # deliberate: split the verb list into lines so
	# the starts can be counted. Quoting it would make one line of the lot and
	# the count would be 0 or 1 whatever happened.
	READY_STARTS="$(printf '%s\n' $READY_CALLS | grep -c '^start$')"
	# Reported out here, because dom_state set the flag inside a subshell.
	[ -s "$ready_cap" ] && check "wait_for_domain_ready terminated without hitting the 200-poll brake" yes no
}

ready_run "running" yes yes 180
check "an already-running guest with its agent up: rc 0" 0 "$READY_RC"
check "an already-running guest: no verb is issued at all" "ping" "$READY_CALLS"
check "an already-running guest: nothing is waited for" 0 "$STARTUP_WAITED"

ready_run "shutoff running" yes yes 180
check "shutoff then running: rc 0" 0 "$READY_RC"
check "shutoff then running: one start, then the ping" "start ping" "$READY_CALLS"

# One start and not two: the re-issue interval is 15s and the polls are 3s
# apart, so a start refused because the domain was still shutting down is
# retried on the interval rather than on the next poll. That is
# graceful_shutdown's own semantics for the mirror-image request, and it is
# what stops a flapping domain from being relaunched every three seconds.
ready_run "inshutdown shutoff running" yes yes 180
check "in shutdown first: still reaches rc 0" 0 "$READY_RC"
check "in shutdown first: one start on the interval, not one per poll" "start ping" "$READY_CALLS"

# THE CASE THAT COSTS 120 SECONDS TODAY. A domain whose definition has no
# org.qemu.guest_agent channel can never answer, and libvirt says so instantly
# -- so the answer is given at once instead of after the whole limit.
ready_run "running" no yes 180
check "no agent channel: 2, the unknown, not 1" 2 "$READY_RC"
check "no agent channel: answered at once, not after the limit" 0 "$STARTUP_WAITED"
check "no agent channel: the state is still reported" running "$STARTUP_STATE"
check "no agent channel: the reason names the channel" yes "$(ready_says 'no org.qemu.guest_agent channel' "$STARTUP_WHY")"
check "no agent channel: it never pinged" "" "$READY_CALLS"

ready_run "running" yes no 30
check "a channel but a silent agent: 2" 2 "$READY_RC"
check "a channel but a silent agent: running is reported, not guessed at" running "$STARTUP_STATE"
check "a channel but a silent agent: it stops at the limit" "in range" "$(ready_in_range "$STARTUP_WAITED" 30 44)"

# resume and dompmwakeup, never start: both states are ACTIVE, and start is
# refused on them. Reachable for real -- stage 22 suspends the source and only
# warns when its own resume fails.
ready_run "paused paused running" yes yes 180
check "paused: rc 0" 0 "$READY_RC"
check "paused: resume, never start" "resume ping" "$READY_CALLS"
ready_run "pmsuspended running" yes yes 180
check "pmsuspended: dompmwakeup, never start" "dompmwakeup ping" "$READY_CALLS"

# A transient domain ceases to exist when it stops, and a transport failure
# reads the same way. Neither is "it failed to start", which is a different
# thing to go and fix.
ready_run "X" yes yes 30
check "an unreadable state: 2, never 1" 2 "$READY_RC"
check "an unreadable state: reported empty rather than guessed" "" "$STARTUP_STATE"
check "an unreadable state: the reason says so" yes "$(ready_says 'could not be read' "$STARTUP_WHY")"
# THE NORMALISATION, asserted from both sides. dom_state now answers with
# virsh's words rather than with nothing, so the caller must recognise failure
# by EXIT STATUS: treat the text as a state and it falls through to the `*)`
# arm, which reports "it never started" and issues `virsh start` at a domain it
# cannot even query. The state must come back empty AND the words must survive.
check "an unreadable state: the error text is not mistaken for a state" "" "$STARTUP_STATE"
check "an unreadable state: and libvirt's own words reach the reason" yes \
	"$(ready_says "$READY_UNREADABLE" "$STARTUP_WHY")"

ready_run "shutoff" yes yes 40
check "never comes up: 1, a definite no" 1 "$READY_RC"
check "never comes up: the state is named" shutoff "$STARTUP_STATE"
check "never comes up: it blames the request, not the guest" yes "$(ready_says 'never brought it up at all' "$STARTUP_WHY")"
check "never comes up: the start is retried, not spammed" "in range" "$(ready_in_range "$READY_STARTS" 2 5)"

# The opposite attribution, and it has to be the other sentence: libvirt
# accepted the start and the domain stopped anyway, so the fault is inside it.
ready_run "shutoff running shutoff" yes no 40
check "boots then dies: 1, not 2" 1 "$READY_RC"
check "boots then dies: it says the start was accepted" yes "$(ready_says 'came up and is' "$STARTUP_WHY")"

ready_run "crashed running" yes yes 180
check "crashed: started rather than given up on" "start ping" "$READY_CALLS"

# LIMIT=0 asks once rather than returning without having asked: the budget
# check is at the bottom of the loop for exactly this.
ready_run "running" yes yes 0
check "limit 0 with a healthy guest: rc 0" 0 "$READY_RC"
check "limit 0 with a healthy guest: it did ask" "ping" "$READY_CALLS"
ready_run "running" yes no 0
check "limit 0 with a silent agent: 2 after one ask" 2 "$READY_RC"

# A non-numeric limit makes every `[ -lt ]` exit 2, which an `if` reads as
# "spent". That degradation is right and has to be audible.
ready_run "running" yes no "90s"
check "a non-numeric limit: answers rather than hangs" 2 "$READY_RC"
check "a non-numeric limit: said out loud" yes "$(ready_says 'not a whole number' "$READY_WARNED")"

# An unreadable definition must not be reported as "no channel": one is a
# permanent property of the domain, the other a transport blip that cures
# itself a poll later.
#
# THE RC AND THE STATE ARE THE SAME EITHER WAY, which is what made the first
# version of this check vacuous -- a mutation turning domain_agent_channel's
# "could not read the XML" into "there is no channel" survived it. What
# actually differs is the WAIT and the REASON: the no-channel answer is given
# at once and names the channel, while this one has to poll to the limit and
# say nothing inside the guest answered.
ready_run "running" unreadable yes 30
check "an unreadable definition: keeps polling, then 2" 2 "$READY_RC"
check "an unreadable definition: not reported as 'no channel'" running "$STARTUP_STATE"
check "an unreadable definition: polls rather than answering at once" "in range" "$(ready_in_range "$STARTUP_WAITED" 30 44)"
check "an unreadable definition: the reason is not the no-channel one" no-channel-not-claimed \
	"$(case "$STARTUP_WHY" in *'no org.qemu.guest_agent channel'*) printf 'claimed there is no channel' ;; *) printf 'no-channel-not-claimed' ;; esac)"

# Put the harness back. Leaving these defined would hand every later section a
# stubbed sleep, dom_state, virsh_uri and warn -- the mistake the orphan-sweep
# section's own ssh_host_cmd stub already caused once in this file.
unset -f sleep dom_state virsh_uri ready_run ready_says ready_in_range
warn() { :; }

echo
echo "=== graceful_shutdown: the budget it is given, and the one poll it owes ==="

# THE SHUTDOWN HALF OF THE LIFECYCLE HAD NO TESTS AT ALL. It is committed code,
# older than the wait_for_domain_ready counterpart above, and the 35 checks
# there cover only the counterpart. This section starts closing that, with the
# defect that costs a VERDICT rather than a few seconds.
#
# WHAT WAS WRONG. The budget was never validated and was tested at the TOP of
# the loop, so a mistyped SOURCE_SHUTDOWN_WAIT_SECONDS -- '120s', or empty --
# made every integer comparison exit 2, which `while` reads as "spent". The
# function then returned "it did not shut down" having never once looked at the
# domain. It had already SENT the shutdown request, so the domain was asked to
# stop and then reported as refusing, by a function that never checked whether
# it had. Stages 11 and 26 stood down on that, quoting a budget of 0s, and bash
# additionally printed `[: 120s : integer expression expected` into the run
# with nothing to tie it to the setting that caused it.
#
# WHY THE STDERR ASSERTION IS THE LOAD-BEARING ONE, and the reason this section
# exists in this shape: once the budget test moves to the bottom of the loop, a
# non-numeric limit degrades to a single pass EITHER WAY -- with the validation
# or without it. The exit status therefore does not discriminate, and a test
# checking only rc would still pass with the validation deleted. What separates
# them is the warning text and the ABSENCE of bash's own complaint on stderr,
# so both are asserted. warn is stubbed into a variable here rather than left
# to write to stderr, which is what makes an empty stderr mean "bash said
# nothing" instead of "nothing was said at all".
#
# THE CLOCK, which is the other half of this function's budget problem.
# `waited` is real elapsed time, not a sum of its own sleeps: every poll costs a
# virsh round trip on top of its sleep, so a sleep-summing loop runs past the
# budget it advertises and then reports the budget as what it waited. Measured
# against a real libvirt at 1.16x to 1.25x over a qemu+ssh URI and 1.00x to
# 1.03x over a local one -- so the caller that quotes the number while saying
# "raise the setting" was quoting the one figure it could not have measured.
#
# Three things follow for this harness, each load-bearing:
#
# The stub clock steps by GS_STEP, deliberately NOT the 3 the code sleeps. Were
# they equal, `SECONDS - begun` and `waited + 3` would compute the same number
# and the defect would be invisible to every assertion below.
#
# The POLL COUNT is what discriminates a real clock from a sleep-counting one.
# SHUTDOWN_WAITED does not: both stop at the limit, so both report roughly the
# limit. What differs is how many polls it took to get there.
#
# Timing is asserted as RANGES, because SECONDS is the real clock and whatever
# the test itself spends lands in `waited` beside the stub's steps.
#
# SECONDS is seeded AWAY FROM ZERO: `begun="$SECONDS"` mutated to `begun=0` is
# invisible to a harness that starts the clock at zero, and in production that
# mutation makes the function poll once and fail every call.
eval "$(extract "$COMMON" graceful_shutdown)"

gs_idx="$WORK/gs.idx"
gs_iter="$WORK/gs.iter"
gs_polls="$WORK/gs.polls"
gs_err="$WORK/gs.err"
gs_cap="$WORK/gs.cap"
# Seconds of stub clock per sleep. Must differ from the 3 the code sleeps --
# see the note above -- and larger is better here, because it swamps whatever
# real time the test itself spends and keeps the poll counts far apart.
GS_STEP=10

sleep() {
	local n
	read -r n <"$gs_iter"
	n=$((n + 1))
	printf '%s' "$n" >"$gs_iter"
	SECONDS=$((SECONDS + GS_STEP))
}
# Cursor and poll count both in files: dom_state is called inside `$(...)`, so
# anything it assigns to a variable dies with the subshell.
dom_state() {
	local i s last n
	read -r n <"$gs_polls"
	n=$((n + 1))
	printf '%s' "$n" >"$gs_polls"
	# THE CAP THAT ACTUALLY CAPS, and it has to live here. A `return 1` from
	# the sleep stub stops nothing, because the code calls `sleep 3` bare and
	# never reads its status -- so a mutation that leaves `waited` unadvanced
	# loops for ever, which is how this was found. Reporting shutoff is the one
	# exit every path through the loop shares, so the brake goes on that, and
	# the flag file carries the failure out of this subshell.
	if [ "$n" -gt 200 ]; then
		printf 'capped' >"$gs_cap"
		printf 'shutoff'
		return 0
	fi
	read -r i <"$gs_idx"
	last=$((${#GS_SEQ[@]} - 1))
	[ "$i" -le "$last" ] || i="$last"
	s="${GS_SEQ[$i]}"
	printf '%s' "$((i + 1))" >"$gs_idx"
	# X stands for "libvirt could not be asked at all", and the real dom_state
	# prints virsh's words on stdout there -- so the stub does, and the check
	# below proves the error text is not mistaken for a state.
	if [ "$s" = X ]; then
		printf "error: failed to get domain 'dom'"
		return 1
	fi
	printf '%s' "$s"
}
virsh_uri() {
	local _uri="$1" verb="$2"
	GS_VERBS="$GS_VERBS $verb"
	return 0
}
log() { :; }
warn() { GS_WARNED="$GS_WARNED|$*"; }

gs_in_range() {
	if [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; then printf 'in range'; else printf '%s' "$1"; fi
}
gs_said() {
	case "$2" in
	*"$1"*) printf 'yes' ;;
	*) printf 'no -- %s' "$2" ;;
	esac
}
gs_run() {
	# shellcheck disable=SC2206 # deliberate word splitting: the state sequence
	GS_SEQ=($1)
	GS_VERBS="" GS_WARNED=""
	printf '0' >"$gs_idx"
	printf '0' >"$gs_iter"
	printf '0' >"$gs_polls"
	: >"$gs_err"
	: >"$gs_cap"
	SECONDS=1000
	GS_RC=0
	# stderr to a file, and the call is NOT in a subshell, so the stubbed
	# warn's variable survives while bash's own diagnostics are captured.
	graceful_shutdown qemu:///x dom "$2" "the vm" 2>"$gs_err" || GS_RC=$?
	read -r GS_POLLS <"$gs_polls"
	read -r GS_SLEEPS <"$gs_iter"
	GS_VERBS="${GS_VERBS# }"
	# shellcheck disable=SC2086 # deliberate: split the verb list into lines
	GS_SHUTDOWNS="$(printf '%s\n' $GS_VERBS | grep -c '^shutdown$')"
	GS_STDERR="$(cat "$gs_err")"
	# Reported here rather than inside the stub, because dom_state runs in a
	# subshell and cannot touch the counters.
	[ -s "$gs_cap" ] && check "graceful_shutdown terminated without hitting the 200-poll brake" yes no
}

# THE DEFECT, stated as the thing the function owes its caller: it has already
# asked the domain to stop, so it owes one look at whether that worked.
gs_run "shutoff" 0
check "a budget of 0 on a stopped domain: rc 0" 0 "$GS_RC"
check "a budget of 0 on a stopped domain: it looked, exactly once" 1 "$GS_POLLS"
check "a budget of 0 on a stopped domain: and slept not at all" 0 "$GS_SLEEPS"
check "a budget of 0 on a stopped domain: one shutdown request" 1 "$GS_SHUTDOWNS"
check "a budget of 0 on a stopped domain: reports 0s waited" 0 "$SHUTDOWN_WAITED"

gs_run "running" 0
check "a budget of 0 on a running domain: rc 1" 1 "$GS_RC"
check "a budget of 0 on a running domain: it still looked once" 1 "$GS_POLLS"
check "a budget of 0 on a running domain: no bash noise" "" "$GS_STDERR"

# THE NON-NUMERIC BUDGETS. rc cannot tell these from the unvalidated version,
# so what is asserted is the warning and the clean stderr. '-5' and '1.5' are
# in the list because a budget can be mistyped in more ways than one and all
# of them reach the same integer comparison.
for gs_bad in '120s' '' '-5' '1.5' 'abc'; do
	gs_run "shutoff" "$gs_bad"
	check "a budget of '$gs_bad': answers rather than hanging, rc 0" 0 "$GS_RC"
	check "a budget of '$gs_bad': said out loud" yes "$(gs_said 'not a whole number' "$GS_WARNED")"
	check "a budget of '$gs_bad': names a setting to go and fix" yes "$(gs_said 'SHUTDOWN_WAIT_SECONDS' "$GS_WARNED")"
	check "a budget of '$gs_bad': bash printed nothing of its own" "" "$GS_STDERR"
	check "a budget of '$gs_bad': it read the domain once" 1 "$GS_POLLS"
	# AND AGAIN ON A DOMAIN THAT HAS NOT STOPPED, which is the only case that
	# actually REACHES the comparison. A stopped domain returns on the first
	# poll, so it never evaluates the budget and cannot tell a validated limit
	# from an unvalidated one -- the arms above pass either way. This one is
	# what catches a validation that warns and then leaves the bad value in
	# place: `[ 0 -lt '120s' ]` puts bash's own complaint on stderr.
	gs_run "running" "$gs_bad"
	check "a budget of '$gs_bad' on a running domain: rc 1" 1 "$GS_RC"
	check "a budget of '$gs_bad' on a running domain: one poll, no spin" 1 "$GS_POLLS"
	check "a budget of '$gs_bad' on a running domain: and still no bash noise" "" "$GS_STDERR"
done

# A VALID BUDGET IS STILL NOT WARNED ABOUT -- otherwise the warning above
# could be satisfied by warning always, which proves nothing.
gs_run "shutoff" 30
check "a valid budget: nothing is warned" "" "$GS_WARNED"

# THE ORDINARY PATH, which the change must leave alone.
gs_run "running running shutoff" 30
check "a guest that stops on the third poll: rc 0" 0 "$GS_RC"
check "a guest that stops on the third poll: three polls, two sleeps" "3/2" "$GS_POLLS/$GS_SLEEPS"
# Three polls is two stub steps, which is PAST the 15s cadence, so a second
# request here is correct -- the cadence is wall time, not poll count. The
# no-spam property is the case below, where the guest stops inside the window.
check "a guest that stops on the third poll: re-asked once the cadence passed" 2 "$GS_SHUTDOWNS"
check "a guest that stops on the third poll: reports the two steps it slept" "in range" \
	"$(gs_in_range "$SHUTDOWN_WAITED" "$((GS_STEP * 2))" "$((GS_STEP * 2 + 9))")"

# THE NO-SPAM PROPERTY, which is the whole reason there is a cadence rather
# than a request per poll: a guest that stops inside the first window is asked
# exactly once.
gs_run "running shutoff" 30
check "a guest that stops inside the cadence window: rc 0" 0 "$GS_RC"
check "a guest that stops inside the cadence window: asked exactly once" 1 "$GS_SHUTDOWNS"
check "a guest that stops inside the cadence window: two polls, one sleep" "2/1" "$GS_POLLS/$GS_SLEEPS"

gs_run "running" 30
check "a guest that never stops: rc 1" 1 "$GS_RC"
check "a guest that never stops: it spends the whole budget" "in range" "$(gs_in_range "$SHUTDOWN_WAITED" 30 39)"
# THE ASSERTION THAT CATCHES A SLEEP-COUNTING CLOCK, and the only one that
# can. The stub steps the clock by GS_STEP while the code sleeps 3, so a loop
# reading the real clock needs about limit/GS_STEP polls to spend its budget
# and one summing its own sleeps needs limit/3 -- four against eleven here.
# Both still stop at the limit and both still report roughly 30, which is why
# SHUTDOWN_WAITED above cannot tell them apart.
check "a guest that never stops: polls on the clock, not on its own sleeps" "in range" \
	"$(gs_in_range "$GS_POLLS" 3 5)"

# The re-send is the reason this function exists rather than being one virsh
# call: libvirt does not retry a request a booting guest dropped. At 3s per
# poll and a 15s cadence, a 45s budget sends the first plus three more.
# A long budget, so the RATE is what is asserted rather than a count that two
# different cadence bugs can both land inside. At 15s cadence over ~95s of
# stub clock a correct loop asks about six times; one that never resets its
# cadence asks on every poll past the first window (ten), and one that resends
# only once asks twice. The range excludes both.
gs_run "running" 95
check "a guest that never stops: the request is re-sent on a cadence" "in range" \
	"$(gs_in_range "$GS_SHUTDOWNS" 4 8)"
# The cadence is measured off the same clock as the budget. Were it still
# counting sleeps it would drift exactly as the budget did, and by more the
# slower the transport -- so a stub stepping 10 against a 15s cadence sends on
# every second poll, where a sleep-counting one sends on every fifth.
check "a guest that never stops: and not on every poll" yes \
	"$([ "$GS_SHUTDOWNS" -lt "$GS_POLLS" ] && echo yes || echo no)"

# An unreadable state is not "shutoff". Reporting a domain stopped on the
# strength of a query that failed is the one error direction that matters here.
# (The transient-domain case, where an absent domain really has stopped, is a
# separate finding and is deliberately not asserted either way.)
gs_run "X" 12
check "an unreadable state: not mistaken for stopped" 1 "$GS_RC"
check "an unreadable state: it kept asking" "in range" "$(gs_in_range "$GS_POLLS" 2 4)"

# --- the pins ----------------------------------------------------------------
gs_src="$(extract "$COMMON" graceful_shutdown)"
# shellcheck disable=SC2016 # the needles are source text, not values to expand
{
	check "the budget is validated against a whole-number pattern" yes \
		"$(has "'' | *[!0-9]*)" "$gs_src")"
	check "the loop itself is unconditional" yes "$(has 'while :; do' "$gs_src")"
	check "and the budget is tested at the bottom of it" yes \
		"$(has '[ "$waited" -lt "$limit" ] || break' "$gs_src")"
	# The request has always gone out before the loop; the defect was that
	# nothing then read the result. Pinned so a future edit cannot make the
	# first poll conditional again without failing here too.
	check "the shutdown request still precedes the loop" yes \
		"$(has 'shutdown "$domain" >/dev/null 2>&1 || true

	while :; do' "$gs_src")"

	# The clock, pinned as well as exercised. The behavioural check above
	# catches a sleep-counting loop by its poll count; these say which line is
	# supposed to be there, so a failure points at the edit rather than at a
	# number.
	check "the budget counts from a captured SECONDS" yes \
		"$(has 'local begun="$SECONDS"' "$gs_src")"
	check "and is read off the clock, never accumulated" yes \
		"$(has 'waited=$((SECONDS - begun))' "$gs_src")"
	check "nothing adds up its own sleeps" no "$(has 'waited + 3' "$gs_src")"
	# The cadence has to move with the budget. Left summing sleeps it would
	# drift exactly as the budget did, which is the same bug in a second place.
	check "the re-send cadence is measured off that clock too" yes \
		"$(has '[ $((waited - last_send)) -ge "$resend_every" ]' "$gs_src")"
	check "and nothing tracks it by accumulation" no "$(has 'since_send' "$gs_src")"
}

# AND THE SAME TYPO IS REFUSED AT STARTUP, which is the layer that can name the
# line of bench.conf to go and fix. The function-level validation above cannot:
# lib/common.sh is sourced by things that are not bench.sh and does not know
# where its argument came from, so the most it can do is warn and degrade.
#
# Pinned against the FILE rather than a function, because this is top-level
# configuration code with nothing to extract. Each knob must be defaulted and
# then checked with the `2>/dev/null` form -- without that redirect the die
# message arrives with bash's own integer-expression complaint stapled to it,
# which is the noise the whole finding was about.
for gs_knob in TARGET_SHUTDOWN_WAIT_SECONDS SOURCE_SHUTDOWN_WAIT_SECONDS SOURCE_READY_WAIT_SECONDS; do
	# Split in two so a failure says WHICH half broke. As one exact-line pin
	# these caught every mutation and reported the same thing for all of them,
	# which is a pin doing its job badly: the shape of the test and the
	# consequence of failing it are different mistakes to make.
	check "$gs_knob is checked at startup, zero allowed, bash kept quiet" yes \
		"$(grep -qF "[ \"\$$gs_knob\" -ge 0 ] 2>/dev/null" "$BENCH" && echo yes || echo no)"
	check "$gs_knob's refusal ends the run and names the config file" yes \
		"$(grep -qF "|| die \"\$CONF: $gs_knob must be a non-negative integer" "$BENCH" && echo yes || echo no)"
	# The drift guard, counted rather than forbidden: EXACTLY ONE
	# `${KNOB:-...}` is correct and it is the startup line that sets the
	# default. A second one at a call site is dead text that still reads as
	# authoritative, and the two copies can disagree with nothing to say which
	# wins; none at all means the default was dropped and `set -u` ends the run
	# on an unset variable instead. So the count is the assertion.
	check "$gs_knob takes its default in exactly one place" 1 \
		"$(grep -cF "\${$gs_knob:-" "$BENCH")"
done
# The idiom predates this change; pinned so the three above cannot be the only
# ones checked if a later edit drops it.
check "GUEST_AGENT_TIMEOUT is still refused at startup too" yes \
	"$(grep -qF '[ "$GUEST_AGENT_TIMEOUT" -ge 0 ] 2>/dev/null || die' "$BENCH" && echo yes || echo no)"

# The guard EXERCISED, not just pinned: a pin says the line is there, this says
# the line does what it is there for. Negative values matter as much as
# unparseable ones -- a budget of -5 is not a whole number of seconds either.
gs_guard() {
	local rc=0
	[ "$1" -ge 0 ] 2>/dev/null || rc=1
	printf '%s' "$rc"
}
for gs_ok in 0 1 120 180 999; do
	check "a budget of '$gs_ok' passes the startup guard" 0 "$(gs_guard "$gs_ok")"
done
for gs_no in '120s' '' '-5' '1.5' 'abc' ' ' '0x10'; do
	check "a budget of '$gs_no' is rejected by the startup guard" 1 "$(gs_guard "$gs_no")"
done
unset -f gs_guard

unset -f sleep dom_state virsh_uri graceful_shutdown gs_run gs_in_range gs_said
warn() { :; }

echo
echo "=== the guest-agent wait, and the three stages that asked without it ==="

# TWO FIXES TESTED TOGETHER, because the first is what makes the second
# affordable.
#
# (1) wait_for_guest_agent pinged blind. A domain whose definition carries no
#     org.qemu.guest_agent channel can never answer, so a call against one
#     spent the whole GUEST_AGENT_TIMEOUT reaching the conclusion a single
#     dumpxml hands over. With six call sites and a 120s default that is up to
#     twelve minutes a run. npftest's own fixture is exactly such a domain,
#     which is why this half is measurable anywhere.
#
# (2) Stages 12, 13 and 15 asked the guest with nothing in front of them,
#     while stages 8, 10 and 16 all waited first. 12 and 15 SKIP on the false
#     negative; 13 degrades to -reinit and still reports PASS, dropping the
#     overlay-discard assertion that is the only reason 13b exists. All three
#     messages blame the operator's guest agent for the harness asking early.
#
# Without (1), (2) would have added those twelve minutes to a --stages all run
# on an agentless source and changed no outcome at all.
#
# THE TWO TRAPS the wait_for_domain_ready section above documents apply here
# unchanged. The sleep stub must ADVANCE SECONDS, because the loop measures
# real elapsed time and a stub clock that stands still never terminates. And
# the counters live in FILES, because guest_exec_available captures its virsh
# call in `$(...)` and a variable counter dies with the subshell.
#
# THE STAGE BODIES ARE PINNED TO THEIR SOURCE TEXT rather than transcribed. A
# transcription tests the transcription: delete the three inserted lines from
# bench.sh and every behavioural arm below still passes, which is the trap
# stage 28's disk readers are pinned against further up. The pins are what
# make deleting a line a FAILURE, and they pin ORDER as well as presence --
# a wait that runs after the probe it is meant to precede is no wait at all.
eval "$(extract "$BENCH" wait_for_guest_agent)"
eval "$(extract "$BENCH" guest_exec_available)"
eval "$(extract "$COMMON" domain_agent_channel)"

ga_pings="$WORK/ga.pings"
ga_sleeps="$WORK/ga.sleeps"
ga_xml="$WORK/ga.xml"
ga_cap="$WORK/ga.cap"
SOURCE_URI=qemu:///ga
SOURCE_DOMAIN=ga-dom

ga_bump() {
	local n
	read -r n <"$1"
	printf '%s' "$((n + 1))" >"$1"
}
ga_in_range() {
	if [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; then printf 'in range'; else printf '%s' "$1"; fi
}
sleep() {
	ga_bump "$ga_sleeps"
	# The clock advances, which is the whole reason the real loop terminates.
	# The runaway brake is on the ping, not here -- see virsh_uri below.
	SECONDS=$((SECONDS + 5))
}
virsh_uri() {
	local _uri="$1" verb="$2" _gan
	shift 2
	case "$verb" in
	dumpxml)
		ga_bump "$ga_xml"
		case "$GA_CHANNEL" in
		unreadable) return 1 ;;
		yes) printf "<domain><devices><channel type='unix'><target type='virtio' name='org.qemu.guest_agent.0'/></channel></devices></domain>" ;;
		*) printf '<domain><devices></devices></domain>' ;;
		esac
		;;
	qemu-agent-command)
		ga_bump "$ga_pings"
		# THE BRAKE, on the ping rather than on the sleep: the code calls
		# `sleep 5` bare and never reads its status, so a `return 1` from the
		# sleep stub stops nothing and a mutation that leaves `elapsed`
		# unadvanced loops for ever. An answering agent is this loop's one
		# unconditional exit, so that is what the cap forces.
		read -r _gan <"$ga_pings"
		if [ "$_gan" -gt 200 ]; then
			printf 'capped' >"$ga_cap"
			return 0
		fi
		# A channel-less domain's agent call is refused by libvirt outright,
		# so the stub refuses it too. Modelling it as answerable would let
		# the gate look load-bearing for the wrong reason -- the exit status
		# would differ where in reality it does not, and the PING AND SLEEP
		# COUNTS are what actually prove the function short-circuited.
		# "unreadable" is not "absent": a definition that could not be read
		# may well have a channel, so only a definite no refuses here.
		[ "$GA_CHANNEL" != no ] || return 1
		[ "$SECONDS" -ge "$GA_READY_AT" ] || return 1
		case "$*" in
		*guest-info*) printf '{"return":{"supported_commands":[{"name":"guest-exec","enabled":true,"success-response":true}]}}' ;;
		esac
		;;
	esac
	return 0
}
warn() { GA_WARNED="$GA_WARNED|$*"; }

ga_run() {
	GA_CHANNEL="$1" GA_READY_AT="$2"
	GA_WARNED=""
	printf '0' >"$ga_pings"
	printf '0' >"$ga_sleeps"
	printf '0' >"$ga_xml"
	: >"$ga_cap"
	SECONDS=0
	GA_RC=0
	wait_for_guest_agent "$3" || GA_RC=$?
	read -r GA_PINGS <"$ga_pings"
	read -r GA_SLEEPS <"$ga_sleeps"
	read -r GA_XML <"$ga_xml"
	GA_WAITED="$SECONDS"
	[ -s "$ga_cap" ] && check "wait_for_guest_agent terminated without hitting the 200-ping brake" yes no
}

# THE FIX (1) CASE. A channel-less domain is answered without a single ping
# and without a single sleep -- zero is the assertion, not "fewer".
ga_run no 0 120
check "no agent channel: it does not wait" 1 "$GA_RC"
check "no agent channel: not one ping is sent" 0 "$GA_PINGS"
check "no agent channel: not one sleep is spent" 0 "$GA_SLEEPS"
check "no agent channel: one dumpxml answered it" 1 "$GA_XML"
case "$GA_WARNED" in
*"no org.qemu.guest_agent channel"*) check "no agent channel: the warning names the channel" yes yes ;;
*) check "no agent channel: the warning names the channel" yes "no -- $GA_WARNED" ;;
esac

# AND THE THIRD ANSWER IS NOT FOLDED IN. An unreadable definition is a
# transport blip, not evidence about the domain, so it must still poll.
ga_run unreadable 99999 30
check "an unreadable definition: still polls rather than giving up" 1 "$GA_RC"
check "an unreadable definition: it did ping" yes "$([ "$GA_PINGS" -gt 0 ] && echo yes || echo no)"
check "an unreadable definition: it spent its budget" "in range" "$(ga_in_range "$GA_WAITED" 30 44)"

# COSTS NOTHING WHEN THE AGENT IS ALREADY UP. This is the arm that stops the
# fix from being tested only in its failing direction: a wait that is wrong in
# the other direction (bad timeout variable, an early return) fails here while
# the channel-less arm above still passes.
ga_run yes 0 120
check "an agent already answering: rc 0" 0 "$GA_RC"
check "an agent already answering: exactly one ping" 1 "$GA_PINGS"
check "an agent already answering: nothing slept" 0 "$GA_SLEEPS"
check "an agent already answering: nothing waited" 0 "$GA_WAITED"

# A GUEST STILL BOOTING is waited for, which is the whole point of the
# function and the reason stages 12, 13 and 15 now call it.
ga_run yes 30 120
check "an agent that comes up at 30s: rc 0" 0 "$GA_RC"
check "an agent that comes up at 30s: it waited for it" "in range" "$(ga_in_range "$GA_WAITED" 30 44)"
check "an agent that comes up at 30s: it pinged more than once" yes "$([ "$GA_PINGS" -gt 1 ] && echo yes || echo no)"

# AND A CHANNEL THAT NEVER ANSWERS still times out, loudly. The gate must not
# have turned a genuine timeout into a silent pass.
ga_run yes 99999 30
check "a channel but no answer: rc 1 at the limit" 1 "$GA_RC"
check "a channel but no answer: it spent the budget" "in range" "$(ga_in_range "$GA_WAITED" 30 44)"
case "$GA_WARNED" in
*"did not answer within"*) check "a channel but no answer: said out loud" yes yes ;;
*) check "a channel but no answer: said out loud" yes "no -- $GA_WARNED" ;;
esac

# The probe the wait exists to protect still works on a ready guest, so the
# two are wired together rather than merely both present.
ga_run yes 0 120
check "guest_exec_available agrees once the agent answers" 0 "$(guest_exec_available && echo 0 || echo 1)"

# --- the pins ----------------------------------------------------------------
ga_wait_src="$(extract "$BENCH" wait_for_guest_agent)"
ga_wedge="$(extract "$BENCH" stage_wedge)"
ga_checksum="$(extract "$BENCH" stage_checksum)"
ga_barrier="$(extract "$BENCH" stage_commit_barrier)"

ga_before() {
	local a b body
	# COMMENT LINES ARE STRIPPED FIRST. Every one of these functions MENTIONS
	# guest_exec_available in the comment explaining why the wait precedes it
	# -- "on timeout, fall through to guest_exec_available anyway" -- and a
	# prose mention is not a call. Without this, the pin reads the order of
	# the explanation rather than the order of the code, and it fails on
	# stage 8, which has had the wait all along.
	body="$(printf '%s\n' "$3" | grep -v '^[[:space:]]*#')"
	a="$(printf '%s\n' "$body" | grep -n -F -- "$1" | head -1 | cut -d: -f1)"
	b="$(printf '%s\n' "$body" | grep -n -F -- "$2" | head -1 | cut -d: -f1)"
	if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then printf 'yes'; else printf 'no'; fi
}

# shellcheck disable=SC2016 # the needles are source text, not values to expand
{
	check "the wait asks for the channel before it pings anything" yes \
		"$(ga_before 'domain_agent_channel' 'guest-ping' "$ga_wait_src")"
	# Pinned to the exact comparison: `!= 0` or `-ne 0` here would fold the
	# unreadable-XML answer into "no channel", which the behavioural arm above
	# catches -- but the text pin says WHICH of the three answers is allowed to
	# short-circuit, where the arm only says one of them must not.
	check "and only a definite no short-circuits it" yes \
		"$(has '[ "$chan" = 1 ]' "$ga_wait_src")"

	check "stage 12 waits for the agent before it probes guest-exec" yes \
		"$(ga_before 'wait_for_guest_agent || true' 'if ! guest_exec_available' "$ga_wedge")"
	# Bare on purpose: stage 12 probes and dirties unconditionally, so a
	# GUEST_DIRTY guard copied from its siblings would skip the wait on
	# exactly the path that cannot proceed without it.
	check "stage 12's wait is unconditional, like its own probe" no \
		"$(has '[ "$GUEST_DIRTY" = yes ] && { wait_for_guest_agent' "$ga_wedge")"

	# Stages 13 and 15 guard inline instead of returning early on DRY_RUN, so
	# the prefix is load-bearing: without it a --dry-run blocks for the whole
	# GUEST_AGENT_TIMEOUT pinging a guest it will never touch. Pinned as one
	# string so dropping just the prefix fails.
	check "stage 13 waits, and not during a dry run" yes \
		"$(has '[ "$DRY_RUN" != yes ] && [ "$GUEST_DIRTY" = yes ] && { wait_for_guest_agent || true; }' "$ga_checksum")"
	check "stage 13 waits before it probes" yes \
		"$(ga_before 'wait_for_guest_agent' 'guest_exec_available' "$ga_checksum")"
	check "stage 15 waits, and not during a dry run" yes \
		"$(has '[ "$DRY_RUN" != yes ] && [ "$GUEST_DIRTY" = yes ] && { wait_for_guest_agent || true; }' "$ga_barrier")"
	check "stage 15 waits before it probes" yes \
		"$(ga_before 'wait_for_guest_agent' 'guest_exec_available' "$ga_barrier")"

	# The siblings the three were copied from, pinned so a future edit cannot
	# quietly take the wait away from the stages that already had it.
	for ga_s in stage_verify_long stage_restore stage_interrupted_reinit; do
		check "$ga_s still waits before it probes" yes \
			"$(ga_before 'wait_for_guest_agent' 'guest_exec_available' "$(extract "$BENCH" "$ga_s")")"
	done
}

# Put the harness back, and the two source globals with it: a later section
# that read SOURCE_URI would otherwise get this stub's fake URI.
unset -f sleep virsh_uri wait_for_guest_agent guest_exec_available ga_run ga_bump ga_before ga_in_range
unset SOURCE_URI SOURCE_DOMAIN
warn() { :; }

echo
echo "=== stages 16 and 19: which displaced sets may be swept, and which may not ==="

# WHAT THIS SECTION IS FOR. Both stages force -replaced-disk-action=rename and
# both already sweep on their ordinary paths, so neither had stage 20's
# accumulate-for-ever defect. Reading every exit found the opposite defect in
# stage 16 and a narrow version of stage 20's in stage 19:
#
#   - stage 16's closing sweep was UNCONDITIONAL. A -reinit renames each replica
#     disk aside before writing its new base, so a heal that died after the
#     rename leaves that set as the only complete copy of the replica -- the one
#     the mv-back restored and proved exact -- beside part-written bases, with
#     nothing after that line to rebuild them. The sweep deleted it.
#   - stage 19 leaked a set on two early returns, because its RETURN trap
#     restored the knob and nothing else.
#
# And the thing that makes this dangerous to "tidy": on most of the exits that
# leave a set behind, the set IS the complete replica. A sweep added at any of
# them destroys the pair while looking like cleanup, so the checks below pin
# where a sweep must NOT be as firmly as where it must.
#
# The dry-run branch is cut out of both, for the reason stage 20's section
# gives: it repeats the stage's sync calls at a deeper indent, so bare counts
# and first-match line numbers measure it instead of the real path.
s1619_real() {
	extract "$BENCH" "$1" | awk '
		/^\tif \[ "\$DRY_RUN" = yes \]; then/ { skip = 1 }
		skip && /^\tfi$/ { skip = 0; next }
		!skip { print }
	'
}
stage16="$(s1619_real stage_interrupted_reinit)"
stage19="$(s1619_real stage_leftovers)"
s1619_code() { printf '%s' "$1" | grep -v '^[[:space:]]*#'; }
s1619_line() { s1619_code "$1" | grep -n -- "$2" | sed -n '1s/:.*//p'; }
s1619_between() {
	# How many times PATTERN appears strictly between FROM and TO. Used to
	# assert that a sweep is ABSENT from a span, which is the only way to pin
	# "do not tidy this".
	local text="$1" from="$2" to="$3" pat="$4" a b
	a="$(s1619_line "$text" "$from")"
	b="$(s1619_line "$text" "$to")"
	if [ -z "$a" ] || [ -z "$b" ] || [ "$a" -ge "$b" ]; then printf 'bad-span'; return; fi
	s1619_code "$text" | sed -n "$((a + 1)),$((b - 1))p" | grep -c -- "$pat"
}

# --- stage 16: the closing sweep is gated on the heal having succeeded ------
# ANCHORED on the line end: the same test is also written as a one-liner that
# continues with `fo_ok=0; else ...`, for the assertion that the heal succeeded,
# and an unanchored pattern finds that one first -- which would count 2 here and
# would have the ordering check below compare against the wrong line.
s16_gate_line='if \[ "\$heal_sync_rc" = 0 \]; then$'
check "the closing sweep is gated, not unconditional" 1 \
	"$(s1619_code "$stage16" | grep -c -- "$s16_gate_line")"
check "and the heal's exit status is captured before it" yes \
	"$([ "$(s1619_line "$stage16" 'heal_sync_rc="\$RUN_RC"')" -lt "$(s1619_line "$stage16" "$s16_gate_line")" ] && echo yes || echo no)"
check "the gate wraps the sweep and nothing else" 1 \
	"$(s1619_code "$stage16" | grep -A1 -- "$s16_gate_line" | grep -c '^[[:space:]]*sweep_replaced_disks$')"
# The gate retyped and driven, because the stage is 470 lines and cannot be
# called -- the same split stage 28's teardown test uses: pin the text above,
# prove the behaviour here.
s16_swept="$WORK/s16.swept"
s16_fake_sweep() { printf 'swept\n' >>"$s16_swept"; }
s16_gate() {
	: >"$s16_swept"
	local heal_sync_rc="$1"
	if [ "$heal_sync_rc" = 0 ]; then
		s16_fake_sweep
	fi
	wc -l <"$s16_swept" | tr -d '[:space:]'
}
check "a heal that succeeded has its own aside set swept" 1 "$(s16_gate 0)"
check "a heal that failed keeps it, being the only complete replica" 0 "$(s16_gate 1)"
check "and a heal killed by a signal keeps it too" 0 "$(s16_gate 137)"

# --- stage 16: where a sweep must NOT be -----------------------------------
#
# Between the fault and the mv-back the aside set is the complete replica, and
# that span carries the count assertions, the refusal's stamp check and the
# displacement proof. A sweep anywhere in it destroys both the evidence and the
# documented recovery, and the failures would be reported against vmsync.
check "nothing sweeps between the injected fault and the mv-back" 0 \
	"$(s1619_between "$stage16" 'fault -reinit' "mv -f '\${path}.vmsync-replaced-\${stamp}'" 'sweep_replaced_disks')"
# The cleanup runs on EVERY way out, including a die or a Ctrl+C taken inside
# that span, so a sweep there would fire exactly when the set is irreplaceable.
check "the stage's cleanup reports displaced sets and never removes them" 0 \
	"$(s1619_code "$stage16" | sed -n '/interrupted_reinit_cleanup() {/,/^\t}$/p' | grep -c 'sweep_replaced_disks')"
check "and it does say so, with a count" 1 \
	"$(s1619_code "$stage16" | grep -c 'displaced disk image(s) in \$TARGET_DISK_PATH')"
check "naming the recovery rather than only the problem" 1 \
	"$(s1619_code "$stage16" | grep -c 'vmsync-replaced-<stamp>')"
check "and it reaches report.md, not just the operator's scrollback" 1 \
	"$(s1619_code "$stage16" | grep -c 'INFO \${ir_left} displaced disk image(s) left on the target')"
# Ungraded on purpose: stage_verdict counts a FAIL/PASS/SKIP/N-A prefix, and the
# paths that reach here have already recorded the real finding. Grading this one
# would invent a failure or inflate the skip count.
check "and it is recorded as informational, not as a check" 1 \
	"$(s1619_code "$stage16" | grep -c 'results_row "\$CSV" interrupted-reinit cleanup INFO')"
# Guarded, because both the count and the message compose a path from it.
check "the count is not attempted without TARGET_DISK_PATH" 1 \
	"$(s1619_code "$stage16" | grep -c 'if \[ -n "\${TARGET_DISK_PATH:-}" \]; then')"
# An ASSIGNMENT, so its status is the substitution's, and under pipefail an
# unreachable target returns 255 through it. This cleanup also runs from the
# EXIT trap where errexit is live, so without the fallback a target that has
# gone away aborts it before the promotion is cleared -- and a promoted target
# refuses every sync in the estate, not just this harness's later stages.
check "a target it cannot reach cannot abort the cleanup" 1 \
	"$(s1619_code "$stage16" | grep -c '|| ir_left=0$')"
s16_count_fatal() {
	# $1 yes = with the fallback, no = without. Driven rather than only pinned,
	# because which of the two lines survives a failing ssh is the whole point.
	(
		set -eo pipefail
		failing_ssh() { return 255; }
		inner() {
			local n
			if [ "$1" = yes ]; then
				n="$(failing_ssh | tr -d '[:space:]')" || n=0
			else
				n="$(failing_ssh | tr -d '[:space:]')"
			fi
			printf 'reached-the-promotion-clear'
		}
		inner "$1"
	)
}
check "with the fallback the cleanup runs on to clear the promotion" \
	reached-the-promotion-clear "$(s16_count_fatal yes 2>/dev/null)"
check "and without it a dead target stops it short" "" "$(s16_count_fatal no 2>/dev/null)"

# --- stage 19: the trap sweeps, and the body's own cleanup stays ------------
check "stage 19's trap sweeps as well as restoring the knob" 1 \
	"$(s1619_code "$stage19" | grep -c "trap \"REPLACED_DISK_ACTION='\$saved_action'; sweep_replaced_disks || true\" RETURN")"
# Not replaced by the trap: this one reads the replicas list the stage captured,
# which survives a closing sync that failed, where re-deriving the paths from
# the target's definition may find nothing.
check "and the per-replica removal at the end of the body is still there" 1 \
	"$(s1619_code "$stage19" | grep -c "rm -f '\${rp}'.vmsync-replaced-\*")"
check "including the aside restore-point stores, which the helper cannot reach" 1 \
	"$(s1619_code "$stage19" | grep -c "rm -rf '\$rp_parent'/.replaced-vm-")"
# THE INVARIANT THAT MAKES THE TRAP SAFE. Every early return in this stage
# records its own fo_check first, and there is no return at all inside 19f --
# where the aged set is the documented operator recovery while replica_incomplete
# is set. A return added there would make the trap fire mid-assertion and delete
# the files three of its checks read.
# UNANCHORED, deliberately. This file writes most of its exits as
# `cmd || return 0` or inside a single-line `{ fo_check ...; return 0; }`, so a
# line-initial pattern matches almost none of them -- it let a planted
# `[ -n "$TARGET_HOST" ] || return 0` through this very check. The real span
# contains the word nowhere, so there is nothing to exempt.
check "no return of any form sits between 19f's sweep and the body's cleanup" 0 \
	"$(s1619_between "$stage19" 'incomplete -reinit' "rm -f '\${rp}'.vmsync-replaced-\*" 'return ')"

# --- stage 19: a delta file that went aside with a disk is reclaimed with it --
#
# A rebuild that sets a disk aside sets the delta files beside it aside under
# the disk's displaced name. The sweep has to date such a file by that name and
# take it with the disk: one it could not date would be removed by no duration.
check "a delta file is planted under the name a rebuild sets it aside with, as old as the asides, after they are aged and before the reclaim" 1 \
	"$(s1619_between "$stage19" 'restamp_asides "\$old_stamp"' 'bench_sync "\$sc" reclaim ' "of='\\\${replicas\[0\]}.vmsync-replaced-\\\${old_stamp}_vmsync-cpt-bench-planted' bs=1k count=8")"
check "what is aside is counted once it is planted, and before the reclaim" 1 \
	"$(s1619_between "$stage19" "_vmsync-cpt-bench-planted' bs=1k count=8" 'bench_sync "\$sc" reclaim ' '^	aged="\$(aside_count)"$')"
check "the reclaim is graded on one file more than there are disks before it, and none after" 1 \
	"$(s1619_code "$stage19" | grep -c '^	if \[ "\$aged" = "\$((n + 1))" \] && \[ "\$(aside_count)" = 0 \]; then$')"
# The condition retyped and driven, for the reason given at s16_gate.
s19_gate() {
	local aged="$1" n="$2" left="$3"
	aside_count() { printf '%s\n' "$left"; }
	if [ "$aged" = "$((n + 1))" ] && [ "$(aside_count)" = 0 ]; then echo pass; else echo fail; fi
	unset -f aside_count
}
check "two disks set aside and the delta file, all reclaimed: passes" pass "$(s19_gate 3 2 0)"
check "a delta file that could not be planted does not pass for one that was reclaimed" fail "$(s19_gate 2 2 0)"
check "one file left behind fails, and it is the delta file where the sweep cannot date it" fail "$(s19_gate 3 2 1)"

# --- stage 16: what an ordinary sync does with that replica ------------------
#
# A scheduler's next sync meets the replica the interrupted rebuild left. Every
# check it makes of that replica refuses it, each for a reason of its own, and
# the first to meet it is the one an operator reads. So the stage asks for the
# refusal that names the rebuild, and for a pair that is left as it was.
#
# Where the stage asks is pinned in its text. What it asks is in two functions
# of their own, and those are run here against a played pair: a replica with
# two disks, each set aside under one stamp, and a source with one checkpoint.
check "the stage asks about the ordinary sync once, after it has counted the files set aside and before the first promotion" 1 \
	"$(s1619_between "$stage16" 'every disk has exactly one aside file and they all share that one stamp' 'refuse-promote' '^	interrupted_reinit_ordinary_sync "\$sc" "\$stamp"$')"
check "and nowhere else" 1 "$(s1619_code "$stage16" | grep -c 'interrupted_reinit_ordinary_sync')"
# The dry run is cut out of stage16 above, so it is read here on its own.
s16o_dry="$(extract "$BENCH" stage_interrupted_reinit | awk '/^\tif \[ "\$DRY_RUN" = yes \]; then/ { on = 1 } on { print } on && /^\tfi$/ { exit }')"
check "a dry run prints that sync after the interrupted rebuild, and before the stage gives the bench its setting back" \
	"baseline -reinit|fault -reinit|ordinary-sync|setting back" \
	"$(printf '%s\n' "$s16o_dry" | sed -n -e 's/^		bench_sync "\$sc" \(baseline -reinit\)$/\1/p' -e 's/^		bench_sync "\$sc" \(fault -reinit\) .*$/\1/p' -e 's/^		bench_sync "\$sc" \(ordinary-sync\)$/\1/p' -e 's/^		REPLACED_DISK_ACTION="\$IR_SAVED_REPLACED_DISK_ACTION"$/setting back/p' | tr '\n' '|' | sed 's/|$//')"
check "and records the check on it as one that did not run" 1 \
	"$(printf '%s\n' "$s16o_dry" | grep -c '^		fo_check "\$sc" "an ordinary sync refuses the interrupted rebuild and names it" 0$')"

eval "$(extract "$BENCH" replica_incomplete)"
eval "$(extract "$BENCH" interrupted_reinit_state)"
eval "$(extract "$BENCH" interrupted_reinit_ordinary_sync)"
# What this section plays over, put back when it is done.
s16o_saved_ssh="$(declare -f ssh_host_cmd)"
s16o_saved_fo="$(declare -f fo_check)"
SOURCE_URI=qemu:///system
TARGET_URI=qemu+ssh://root@target/system
SOURCE_DOMAIN=s16
TARGET_DOMAIN=s16-tgt
TARGET_HOST=target

s16o="$WORK/s16o"
mkdir -p "$s16o/logs"
s16o_stamp=1766900123
s16o_record="verb=reinit,at=$s16o_stamp,action=9f3c1a2b4d5e6f70,host=hv-a,aside=$s16o_stamp"
# s16o_pair -- the played pair as the interrupted rebuild left it, and nothing
# noted yet of what is asked of it
s16o_pair() {
	printf '%s' "$s16o_record" >"$s16o/record"
	printf '%s' "vmsync-cpt-2612290917-d774-000004" >"$s16o/checkpoint"
	printf '%s' "1766899000" >"$s16o/synced"
	printf '%s\n' "/r/vda.qcow2 4096 1766900130" "/r/vda.qcow2.vmsync-replaced-$s16o_stamp 8192 1766899000" \
		"/r/vdb.qcow2 2048 1766900131" "/r/vdb.qcow2.vmsync-replaced-$s16o_stamp 16384 1766899001" >"$s16o/files"
	# virsh ends its list with an empty line
	printf '%s\n' "vmsync-cpt-2612291010-a1b2-000001" "" >"$s16o/chain"
	: >"$s16o/read"
	: >"$s16o/asked"
	: >"$s16o/virsh"
	: >"$s16o/did"
	: >"$s16o/rows"
}
s16o_whole="$s16o_record|vmsync-cpt-2612290917-d774-000004|1766899000|/r/vda.qcow2 4096 1766900130;/r/vda.qcow2.vmsync-replaced-$s16o_stamp 8192 1766899000;/r/vdb.qcow2 2048 1766900131;/r/vdb.qcow2.vmsync-replaced-$s16o_stamp 16384 1766899001;|vmsync-cpt-2612291010-a1b2-000001 "
# S16_PATHS: the disks of the replica, empty when they cannot be listed
target_disk_paths() {
	[ -z "${S16_PATHS-set}" ] || printf '%s\n' ${S16_PATHS-/r/vda.qcow2 /r/vdb.qcow2}
}
vmsync_meta_field() {
	echo "$3 of $2 by $1" >>"$s16o/read"
	case "$3" in
	replica_incomplete) cat "$s16o/record" ;;
	last_checkpoint) cat "$s16o/checkpoint" ;;
	last_sync_timestamp) cat "$s16o/synced" ;;
	esac
}
# S16_TARGET: silent when the target does not answer
ssh_host_cmd() {
	echo "$*" >>"$s16o/asked"
	echo state >>"$s16o/did"
	[ "${S16_TARGET:-answers}" = answers ] || return 255
	cat "$s16o/files"
}
virsh_uri() {
	echo "$*" >>"$s16o/virsh"
	cat "$s16o/chain"
}

# WHAT A SYNC THAT REFUSES HAS TO LEAVE AS IT FOUND IT.
s16o_pair
check "it is the record, the checkpoint and the time the replica records, each disk and each file set aside with its size and its time, and the source's checkpoints" \
	"$s16o_whole" "$(set -euo pipefail; interrupted_reinit_state)"
check "the three are read off the replica's own definition" \
	"replica_incomplete of $TARGET_DOMAIN by $TARGET_URI|last_checkpoint of $TARGET_DOMAIN by $TARGET_URI|last_sync_timestamp of $TARGET_DOMAIN by $TARGET_URI" \
	"$(s16o_pair; interrupted_reinit_state >/dev/null; tr '\n' '|' <"$s16o/read" | sed 's/|$//')"
check "the target is asked about every disk file, and about whatever is set aside under its name" \
	"$TARGET_HOST stat -c '%n %s %Y'  '/r/vda.qcow2' '/r/vda.qcow2'.vmsync-replaced-* '/r/vdb.qcow2' '/r/vdb.qcow2'.vmsync-replaced-*" \
	"$(s16o_pair; interrupted_reinit_state >/dev/null; cat "$s16o/asked")"
check "the source is asked for the names of its checkpoints" "$SOURCE_URI checkpoint-list $SOURCE_DOMAIN --name" \
	"$(s16o_pair; interrupted_reinit_state >/dev/null; cat "$s16o/virsh")"
check "what the source's libvirt warns of while it lists them is not passed on" "$s16o_whole" \
	"$(s16o_pair; virsh_uri() { echo "$*" >>"$s16o/virsh"; echo "warning: said on the way" >&2; cat "$s16o/chain"; }; interrupted_reinit_state 2>&1)"
check "a replica whose disks cannot be listed: the target is not asked, and the rest is read" \
	"$s16o_record|vmsync-cpt-2612290917-d774-000004|1766899000||vmsync-cpt-2612291010-a1b2-000001 |asked 0" \
	"$(s16o_pair; S16_PATHS="" interrupted_reinit_state; echo "|asked $(wc -l <"$s16o/asked" | tr -d ' ')")"
check "a target that does not answer: no file is listed, and the function ends in order under the bench's own shell options" \
	"$s16o_record|vmsync-cpt-2612290917-d774-000004|1766899000||vmsync-cpt-2612291010-a1b2-000001 |0" \
	"$(s16o_pair; (set -euo pipefail; S16_TARGET=silent interrupted_reinit_state); echo "|$?")"
check "a source with no checkpoint: none is listed, and the function ends in order" \
	"${s16o_whole%|*}||0" \
	"$(s16o_pair; printf '\n' >"$s16o/chain"; (set -euo pipefail; interrupted_reinit_state); echo "|$?")"
# And what a target makes of that question, asked of this machine: a disk that
# is set aside, with a delta file beside it, and a disk that is not.
s16o_r="$WORK/s16o-r"
s16o_noise="$WORK/s16o.noise"
mkdir -p "$s16o_r"
printf 'half' >"$s16o_r/vda.qcow2"
printf 'whole!' >"$s16o_r/vda.qcow2.vmsync-replaced-$s16o_stamp"
printf 'delta' >"$s16o_r/vda.qcow2_vmsync-cpt-1"
printf 'other' >"$s16o_r/vdb.qcow2"
touch -d @1700000000 "$s16o_r/vda.qcow2"
touch -d @1700000007 "$s16o_r/vda.qcow2.vmsync-replaced-$s16o_stamp"
touch -d @1700000009 "$s16o_r/vdb.qcow2"
ssh_host_cmd() {
	shift
	sh -c "$*"
}
: >"$s16o_noise"
check "a disk and what is set aside under its name are listed with their sizes and times, a delta file beside it is not, and a disk with nothing set aside is listed alone: in order, and with nothing else said" \
	"$s16o_r/vda.qcow2 4 1700000000;$s16o_r/vda.qcow2.vmsync-replaced-$s16o_stamp 6 1700000007;$s16o_r/vdb.qcow2 5 1700000009;|0|" \
	"$(s16o_pair; (set -euo pipefail; S16_PATHS="$s16o_r/vda.qcow2 $s16o_r/vdb.qcow2" interrupted_reinit_state | cut -d'|' -f4 | tr -d '\n') 2>"$s16o_noise"; echo "|$?|$(cat "$s16o_noise")")"
ssh_host_cmd() {
	echo "$*" >>"$s16o/asked"
	echo state >>"$s16o/did"
	[ "${S16_TARGET:-answers}" = answers ] || return 255
	cat "$s16o/files"
}

# AND THE PHASE. Played: the sync, by what it says and how it ends (S16_SYNC),
# and by what it does to the pair (S16_DID).
s16o_said="ERROR sync failed error=refusing to sync into $TARGET_DOMAIN: a full copy of this replica was STARTED and never recorded as finished (reinit, begun 2025-12-28T05:35:23Z from hv-a, action 9f3c1a2b4d5e6f70) -- so what is under this replica's disk names is whatever that copy left, and no sync can go on from it. Rebuild the replica with -reinit; -reinit-after-failures does that on its own once its count is reached"
s16o_set=". Anything that copy displaced is beside the disks, named with the suffix .vmsync-replaced-$s16o_stamp, and nothing removes it while this record is set"
bench_sync() {
	echo "sync ${*:2}" >>"$s16o/did"
	echo "$1" >"$s16o/scenario"
	RUN_LOG="$s16o/logs/$1.$2.log"
	RUN_RC=1
	case "${S16_SYNC:-refused}" in
	refused) echo "$s16o_said$s16o_set" >"$RUN_LOG" ;;
	ends-well)
		echo "$s16o_said$s16o_set" >"$RUN_LOG"
		RUN_RC=0
		;;
	stands-down)
		echo "$s16o_said$s16o_set" >"$RUN_LOG"
		RUN_RC=75
		;;
	bad-flag)
		echo "$s16o_said$s16o_set" >"$RUN_LOG"
		RUN_RC=2
		;;
	file-time) echo "ERROR sync failed error=target file /r/vda.qcow2 has an mtime 7s newer than the last sync timestamp, beyond the 0s tolerance -- either something wrote to the replica between syncs, or this host's clock and the target's disagree by that much. If it is clock drift, fix NTP or raise -timestamp-tolerance-sec above 7" >"$RUN_LOG" ;;
	disk-there) echo "ERROR sync failed error=full sync requested but target disk already exists on target host: /r/vda.qcow2" >"$RUN_LOG" ;;
	other-words) printf '%s\n' "INFO displaced sets beside the replica, which nothing removes on its own sets=2 oldest_path=/r/vda.qcow2.vmsync-replaced-$s16o_stamp" "ERROR sync failed error=refusing to sync an incremental into $TARGET_DOMAIN: it carries replica_incomplete=\"$s16o_record\", so a full copy into those disks did not finish and the image is part old and part new" >"$RUN_LOG" ;;
	no-set) echo "$s16o_said" >"$RUN_LOG" ;;
	other-set) echo "$s16o_said${s16o_set/$s16o_stamp/1766900124}" >"$RUN_LOG" ;;
	no-dot) echo "$s16o_said${s16o_set/.vmsync-replaced-/-vmsync-replaced-}" >"$RUN_LOG" ;;
	set-only) printf '%s\n' "INFO displaced sets beside the replica, which nothing removes on its own sets=2 oldest_path=/r/vda.qcow2.vmsync-replaced-$s16o_stamp" "ERROR sync failed error=target file /r/vda.qcow2 has an mtime 7s newer than the last sync timestamp" >"$RUN_LOG" ;;
	quiet) : >"$RUN_LOG" ;;
	esac
	case "${S16_DID:-nothing}" in
	cleared) : >"$s16o/record" ;;
	rewrote) printf '%s' "verb=full-sync,at=1766900200,host=hv-a" >"$s16o/record" ;;
	checkpoint) printf '%s' "vmsync-cpt-2612291010-a1b2-000002" >"$s16o/checkpoint" ;;
	synced) printf '%s' "1766900200" >"$s16o/synced" ;;
	disk-size) sed -i 's|^/r/vdb.qcow2 2048 |/r/vdb.qcow2 4096 |' "$s16o/files" ;;
	disk-time) sed -i 's|^/r/vda.qcow2 4096 1766900130$|/r/vda.qcow2 4096 1766900140|' "$s16o/files" ;;
	aside-gone) sed -i "\\|^/r/vdb.qcow2.vmsync-replaced-|d" "$s16o/files" ;;
	aside-more) echo "/r/vdb.qcow2.vmsync-replaced-1766900200 2048 1766900131" >>"$s16o/files" ;;
	source-less) printf '\n' >"$s16o/chain" ;;
	source-more) printf '%s\n' "vmsync-cpt-2612291010-a1b2-000001" "vmsync-cpt-2612291010-a1b2-000002" "" >"$s16o/chain" ;;
	esac
}
fo_check() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$s16o/rows"; }
log_reason() { printf 'the last line of %s' "$1"; }
bench_sync_hint() { printf ' (hint)'; }
# s16o_phase -- the phase, under the bench's own shell options: what each of
# its two checks was given, and how it ended when that was not in order
s16o_phase() {
	s16o_pair
	(
		set -euo pipefail
		interrupted_reinit_ordinary_sync interrupted-reinit "${S16_STAMP-$s16o_stamp}"
	) >/dev/null 2>&1
	# Its status is read here and not after `||`: on the left of `||` bash
	# runs a subshell with errexit ignored for everything inside it, and a
	# line that would end the bench there would pass unnoticed.
	local ended=$?
	[ "$ended" = 0 ] || printf 'ended with %s: ' "$ended"
	awk -F'\t' '{ printf "%s%s", sep, $3; sep = " " }' "$s16o/rows"
}
# s16o_why N -- what the Nth check says when it fails
s16o_why() { awk -F'\t' -v n="$1" 'NR == n { print $4 }' "$s16o/rows"; }
check "a sync that is refused over the rebuild by name, and leaves the pair as it was: both checks pass" "0 0" "$(s16o_phase)"
check "they are recorded for the stage's scenario, under these two names" \
	"interrupted-reinit: an ordinary sync refuses the interrupted rebuild and names it|interrupted-reinit: the refused sync changed nothing on the target or the source" \
	"$(s16o_phase >/dev/null; awk -F'\t' '{ print $1 ": " $2 }' "$s16o/rows" | tr '\n' '|' | sed 's/|$//')"
check "the sync is an ordinary one, of the stage's scenario: no flag is given to it" "interrupted-reinit|sync ordinary-sync" \
	"$(s16o_phase >/dev/null; echo "$(cat "$s16o/scenario")|$(grep '^sync' "$s16o/did")")"
check "the pair is read once before that sync and once after it" "state|sync ordinary-sync|state" \
	"$(s16o_phase >/dev/null; tr '\n' '|' <"$s16o/did" | sed 's/|$//')"
check "one that says so and ends well fails" "1 0" "$(S16_SYNC=ends-well s16o_phase)"
check "one that says so and stands down fails: that is not a failure a rebuild is counted from" "1 0" "$(S16_SYNC=stands-down s16o_phase)"
check "one that says so and ends on any other exit than 1 fails" "1 0" "$(S16_SYNC=bad-flag s16o_phase)"
check "one that is refused on the file time fails: it sends an operator after the clocks" "1 0" "$(S16_SYNC=file-time s16o_phase)"
check "one that is refused over a disk that is in the way fails" "1 0" "$(S16_SYNC=disk-there s16o_phase)"
check "one that names the record in other words than the promotion's fails, also where its log names the set" "1 0" "$(S16_SYNC=other-words s16o_phase)"
check "one that names the rebuild and not what it set aside fails" "1 0" "$(S16_SYNC=no-set s16o_phase)"
check "one that names a set under another stamp fails" "1 0" "$(S16_SYNC=other-set s16o_phase)"
check "the stamp is looked for as it is written, with the dot before it" "1 0" "$(S16_SYNC=no-dot s16o_phase)"
check "one that names the set and is refused for another reason fails" "1 0" "$(S16_SYNC=set-only s16o_phase)"
check "one that says nothing fails" "1 0" "$(S16_SYNC=quiet s16o_phase)"
check "a failed check says the exit it got, the one it wants, the log, and what the log has to say" \
	"exit=75, want 1, and $s16o/logs/interrupted-reinit.ordinary-sync.log has to say 'a full copy of this replica was STARTED and never recorded as finished' and name what was set aside as '.vmsync-replaced-$s16o_stamp'." \
	"$(S16_SYNC=stands-down s16o_phase >/dev/null; s16o_why 1 | sed 's/\. A sync refused for another reason.*$/./')"
check "and ends with the last line of that log and the bench's hint" "the last line of $s16o/logs/interrupted-reinit.ordinary-sync.log (hint)" \
	"$(S16_SYNC=stands-down s16o_phase >/dev/null; s16o_why 1 | sed 's/^.*a file that is gone\. //')"
check "a sync that takes the record away fails the second check" "0 1" "$(S16_DID=cleared s16o_phase)"
check "one that writes another record fails it" "0 1" "$(S16_DID=rewrote s16o_phase)"
check "one that moves the checkpoint the replica records fails it" "0 1" "$(S16_DID=checkpoint s16o_phase)"
check "one that moves the time it records fails it" "0 1" "$(S16_DID=synced s16o_phase)"
check "one that changes the size of a disk fails it" "0 1" "$(S16_DID=disk-size s16o_phase)"
check "one that only touches a disk fails it" "0 1" "$(S16_DID=disk-time s16o_phase)"
check "one that removes a file that was set aside fails it" "0 1" "$(S16_DID=aside-gone s16o_phase)"
check "one that sets another file aside fails it" "0 1" "$(S16_DID=aside-more s16o_phase)"
check "one that removes a checkpoint from the source fails it" "0 1" "$(S16_DID=source-less s16o_phase)"
check "one that makes a checkpoint on the source fails it" "0 1" "$(S16_DID=source-more s16o_phase)"
check "a target that does not answer, before and after: two readings that are equal are not a pair that was left alone" "0 1" "$(S16_TARGET=silent s16o_phase)"
check "a replica whose disks cannot be listed: the same" "0 1" "$(S16_PATHS="" s16o_phase)"
check "the set has to be the one the replica records: under another stamp, both checks fail" "1 1" "$(S16_STAMP=1766900124 s16o_phase)"
check "the second check says both readings when it fails" \
	"before it: '$s16o_whole' after it: '${s16o_whole/$s16o_record|/|}'." \
	"$(S16_DID=cleared s16o_phase >/dev/null; s16o_why 2 | sed 's/\. Each is the record.*$/./')"

eval "$s16o_saved_ssh"
eval "$s16o_saved_fo"
unset -f replica_incomplete interrupted_reinit_state interrupted_reinit_ordinary_sync target_disk_paths vmsync_meta_field virsh_uri bench_sync log_reason bench_sync_hint s16o_pair s16o_phase s16o_why
unset SOURCE_URI SOURCE_DOMAIN TARGET_URI TARGET_DOMAIN TARGET_HOST s16o s16o_stamp s16o_record s16o_whole s16o_r s16o_noise s16o_said s16o_set s16o_dry s16o_saved_ssh s16o_saved_fo

# TWO REBUILDS THAT DO NOT END, ONE AFTER THE OTHER. The first keeps nothing of
# what it replaces, the second sets aside: what it sets aside is what the first
# had written, under a stamp of its own. The record on the replica has to stay
# the first rebuild's, and a promotion must not name the second one's suffix.
#
# Where the stage asks is pinned in its text. What it asks is in functions of
# their own, and those are run here against a played pair: a replica with two
# disks.
check "the stage asks about the two rebuilds once, after its own heal is swept and before it says that every assertion passed" 1 \
	"$(s1619_between "$stage16" "$s16_gate_line" 'every interrupted-rebuild assertion passed' '^		interrupted_reinit_later_rebuild "\$sc" "\$local_uri"$')"
check "and nowhere else" 1 "$(s1619_code "$stage16" | grep -c 'interrupted_reinit_later_rebuild')"
s16l_gate_line='^	if \[ "\$heal_sync_rc" = 0 \] && \[ "\$IR_PROMOTED" = no \]; then$'
check "only of a replica that its heal has rebuilt and that has its role back" 1 \
	"$(s1619_code "$stage16" | grep -c -- "$s16l_gate_line")"
check "that gate wraps the call" 1 \
	"$(s1619_code "$stage16" | grep -A1 -- "$s16l_gate_line" | grep -c '^		interrupted_reinit_later_rebuild "\$sc" "\$local_uri"$')"
check "and any other replica has the phase recorded as one that did not run" 1 \
	"$(s1619_code "$stage16" | grep -A3 -- "$s16l_gate_line" | grep -c '^		results_row "\$CSV" "\$sc" later_rebuild "" "" "" "" "" "" "SKIP the replica was not rebuilt and given its role back"$')"
# The gate retyped and driven, as the closing sweep's is above.
s16l_gate() {
	local heal_sync_rc="$1" IR_PROMOTED="$2"
	if [ "$heal_sync_rc" = 0 ] && [ "$IR_PROMOTED" = no ]; then
		echo asked
	else
		echo not-asked
	fi
}
check "a replica that was rebuilt and has its role back is asked" asked "$(s16l_gate 0 no)"
check "one whose heal failed is not" not-asked "$(s16l_gate 1 no)"
check "one that is still promoted is not" not-asked "$(s16l_gate 0 yes)"

s16l_dry="$(extract "$BENCH" stage_interrupted_reinit | awk '/^\tif \[ "\$DRY_RUN" = yes \]; then/ { on = 1 } on { print } on && /^\tfi$/ { exit }')"
check "a dry run prints the phase's three syncs after the ordinary one: the first with what it replaces deleted, the others with it set aside, and then the stage gives the bench its setting back" \
	"rename|ordinary-sync|delete|fault-keeps-nothing|rename|fault-sets-aside|heal-later|setting back" \
	"$(printf '%s\n' "$s16l_dry" | sed -n -e 's/^		REPLACED_DISK_ACTION=\(rename\)$/\1/p' -e 's/^		REPLACED_DISK_ACTION=\(delete\)$/\1/p' -e 's/^		bench_sync "\$sc" \(ordinary-sync\)$/\1/p' -e 's/^		bench_sync "\$sc" \(fault-keeps-nothing\) -reinit "-test=\$VMSYNC_TEST_DIE_WRITING_BASE"$/\1/p' -e 's/^		bench_sync "\$sc" \(fault-sets-aside\) -reinit "-test=\$VMSYNC_TEST_DIE_WRITING_BASE"$/\1/p' -e 's/^		bench_sync "\$sc" \(heal-later\) -reinit$/\1/p' -e 's/^		REPLACED_DISK_ACTION="\$IR_SAVED_REPLACED_DISK_ACTION"$/setting back/p' | tr '\n' '|' | sed 's/|$//')"
check "and records the phase's checks on the record and on the promotion as ones that did not run" "1 1" \
	"$(printf '%s\n' "$s16l_dry" | grep -c '^		fo_check "\$sc" "the later rebuild leaves the record of the first one as it was" 0$') $(printf '%s\n' "$s16l_dry" | grep -c '^		fo_check "\$sc" "a promotion is refused and does not name what the later rebuild set aside" 0$')"

check "the stage asks what the refused promotion says of the files under the suffix once, after it has found the suffix in the refusal and before it asks whether the refusal wrote anything" 1 \
	"$(s1619_between "$stage16" 'the refusal names the aside files by their exact stamp' 'the refused promotion wrote nothing' '^	interrupted_reinit_refusal_words "\$sc" "\$refuse_log"$')"
check "and nowhere else" 1 "$(s1619_code "$stage16" | grep -c 'interrupted_reinit_refusal_words')"

# What this section plays over, put back when it is done.
s16l_names="ssh_host_cmd fo_check results_row vmsync_on_host retarget_promoted_target kill_orphaned_target_exports abort_orphaned_source_backup sweep_replaced_disks target_disk_paths vmsync_meta_field bench_sync log_reason bench_sync_hint replica_incomplete replica_incomplete_key"
s16l_saved=""
for s16l_f in $s16l_names; do
	s16l_saved="$s16l_saved$(declare -f "$s16l_f" || true)
"
done
s16l_fault_was="${VMSYNC_TEST_DIE_WRITING_BASE-}"
eval "$(extract "$BENCH" replica_incomplete)"
eval "$(extract "$BENCH" replica_incomplete_key)"
eval "$(extract "$BENCH" interrupted_reinit_refusal_words)"
eval "$(extract "$BENCH" interrupted_reinit_aside_stamps)"
eval "$(extract "$BENCH" interrupted_reinit_later_rebuild)"
eval "$(grep -m1 '^VMSYNC_TEST_DIE_WRITING_BASE=' "$BENCH")"
TARGET_URI=qemu+ssh://root@target/system
TARGET_DOMAIN=s16-tgt
TARGET_HOST=target
TARGET_VMSYNC_BIN=/usr/bin/vmsync

s16l="$WORK/s16l"
mkdir -p "$s16l/logs"
s16l_first="verb=reinit,at=1766900123,action=9f3c1a2b4d5e6f70,host=hv-a"
s16l_stamp=1766900200
s16l_second="verb=reinit,at=$s16l_stamp,action=1a2b3c4d5e6f7081,host=hv-a,aside=$s16l_stamp"
s16l_fired="WARNING TEST FAULT $VMSYNC_TEST_DIE_WRITING_BASE: killing this process NOW"
s16l_kept="WARNING this replica already carries an interrupted-copy record; keeping it rather than replacing it. It is the record of the first copy that did not end, and what this run sets aside or removes is whatever that copy left under the disks' names vm=$TARGET_DOMAIN replica_incomplete=$s16l_first"
s16l_armed="INFO recorded on the target that a full copy is starting, so an interrupted one cannot be promoted as a healthy replica vm=$TARGET_DOMAIN replica_incomplete=$s16l_second"
s16l_refusal="ERROR promote error=refusing to promote $TARGET_DOMAIN: no usable replica found on this target: a full copy of this replica was STARTED and never recorded as finished (reinit, begun 2025-12-28T05:35:23Z from hv-a, action 9f3c1a2b4d5e6f70) -- so these disk files may be a HALF-WRITTEN image"
s16l_deleted=". That rebuild was told to delete the disks it replaced (-replaced-disk-action=delete), so it set nothing aside and there is nothing of its own to put back. A file beside a disk with a .vmsync-replaced-<unix> suffix later than that rebuild was set aside by a rebuild that came after it"
s16l_named=". What that copy set aside is beside the disks, in the files named with the suffix .vmsync-replaced-$s16l_stamp: each of them is a disk of the replica as that copy found it. A disk with no such file was not set aside by that copy"
s16l_old=". That complete replica was not destroyed: it is in the files beside each disk named with the suffix .vmsync-replaced-$s16l_stamp, and putting them back over the disks is the recovery"

# s16l_pair -- the played pair before the phase: a replica that carries no
# record, with nothing set aside, whose role is target; and nothing noted yet
s16l_pair() {
	: >"$s16l/record"
	: >"$s16l/files"
	printf '%s' target >"$s16l/role"
	: >"$s16l/did"
	: >"$s16l/asked"
	: >"$s16l/rows"
	: >"$s16l/not-run"
	: >"$s16l/left"
}
# S16L_PATHS: the disks of the replica, empty when they cannot be listed
target_disk_paths() {
	[ -z "${S16L_PATHS-set}" ] || printf '%s\n' ${S16L_PATHS-/r/vda.qcow2 /r/vdb.qcow2}
}
vmsync_meta_field() {
	case "$3" in
	replica_incomplete) cat "$s16l/record" ;;
	replication_role) cat "$s16l/role" ;;
	esac
}
# The target lists what is set aside under one disk's name. S16L_TARGET: silent
# when it does not answer.
ssh_host_cmd() {
	echo "$*" >>"$s16l/asked"
	[ "${S16L_TARGET:-answers}" = answers ] || return 255
	local p
	p="$(printf '%s' "$2" | sed -n "s/^ls -1 '\\([^']*\\)'.*\$/\\1/p")"
	grep -F -- "$p.vmsync-replaced-" "$s16l/files" || true
}
# The three syncs of the phase, each by what it leaves and what it says:
# S16L_FIRST, S16L_SECOND, S16L_HEAL.
bench_sync() {
	echo "sync ${*:2} with what is replaced: $REPLACED_DISK_ACTION" >>"$s16l/did"
	echo "$1" >"$s16l/scenario"
	RUN_LOG="$s16l/logs/$1.$2.log"
	RUN_RC=137
	case "$2" in
	fault-keeps-nothing)
		printf '%s' "$s16l_first" >"$s16l/record"
		: >"$s16l/files"
		echo "$s16l_fired" >"$RUN_LOG"
		case "${S16L_FIRST:-keeps-nothing}" in
		not-fired)
			echo "ERROR invalid -test" >"$RUN_LOG"
			RUN_RC=2
			;;
		no-record) : >"$s16l/record" ;;
		sets-aside)
			printf '%s' "$s16l_first,aside=1766900123" >"$s16l/record"
			printf '%s\n' "/r/vda.qcow2.vmsync-replaced-1766900123" "/r/vdb.qcow2.vmsync-replaced-1766900123" >"$s16l/files"
			;;
		names-a-stamp) printf '%s' "$s16l_first,aside=1766900123" >"$s16l/record" ;;
		leaves-a-file) printf '%s\n' "/r/vdb.qcow2.vmsync-replaced-1766900000" >"$s16l/files" ;;
		full-sync) printf '%s' "verb=full-sync,at=1766900123,host=hv-a" >"$s16l/record" ;;
		esac
		;;
	fault-sets-aside)
		printf '%s\n' "/r/vda.qcow2.vmsync-replaced-$s16l_stamp" "/r/vdb.qcow2.vmsync-replaced-$s16l_stamp" >"$s16l/files"
		printf '%s\n' "$s16l_kept" "$s16l_fired" >"$RUN_LOG"
		case "${S16L_SECOND:-keeps}" in
		replaces)
			printf '%s' "$s16l_second" >"$s16l/record"
			printf '%s\n' "$s16l_armed" "$s16l_fired" >"$RUN_LOG"
			;;
		clears) : >"$s16l/record" ;;
		says-nothing) echo "$s16l_fired" >"$RUN_LOG" ;;
		not-fired)
			echo "$s16l_kept" >"$RUN_LOG"
			RUN_RC=1
			;;
		two-stamps) printf '%s\n' "/r/vda.qcow2.vmsync-replaced-$s16l_stamp" "/r/vdb.qcow2.vmsync-replaced-1766900201" >"$s16l/files" ;;
		nothing-aside) : >"$s16l/files" ;;
		with-a-delta-file) echo "/r/vda.qcow2.vmsync-replaced-${s16l_stamp}_vmsync-cpt-2612290917-d774-000004" >>"$s16l/files" ;;
		esac
		;;
	heal-later)
		RUN_RC=0
		: >"$s16l/record"
		echo "INFO sync completed" >"$RUN_LOG"
		case "${S16L_HEAL:-ends-well}" in
		fails)
			RUN_RC=1
			printf '%s' "$s16l_first" >"$s16l/record"
			;;
		leaves-the-record) printf '%s' "$s16l_first" >"$s16l/record" ;;
		fails-with-no-record) RUN_RC=1 ;;
		esac
		;;
	esac
}
# The promotion, by what it says and how it ends: S16L_PROMOTE.
vmsync_on_host() {
	echo "on $1: $5 ${*:6}" >>"$s16l/did"
	RUN_LOG="$s16l/logs/$4.$5.log"
	RUN_RC=1
	case "${S16L_PROMOTE:-refused}" in
	refused) echo "$s16l_refusal$s16l_deleted" >"$RUN_LOG" ;;
	names-the-suffix) echo "$s16l_refusal$s16l_old" >"$RUN_LOG" ;;
	names-it-as-well) echo "$s16l_refusal$s16l_deleted; see .vmsync-replaced-$s16l_stamp" >"$RUN_LOG" ;;
	not-told) echo "$s16l_refusal" >"$RUN_LOG" ;;
	other-reason) echo "ERROR promote error=refusing to promote $TARGET_DOMAIN: failure_count is 3; a rebuild was told to delete the disks it replaced" >"$RUN_LOG" ;;
	says-nothing) : >"$RUN_LOG" ;;
	accepted)
		echo "$s16l_refusal$s16l_deleted" >"$RUN_LOG"
		RUN_RC=0
		printf '%s' promoted >"$s16l/role"
		;;
	esac
}
# S16L_ROLE_BACK: fails when the role does not go back
retarget_promoted_target() {
	echo "role back: $2 by $3" >>"$s16l/did"
	[ "${S16L_ROLE_BACK:-takes}" = takes ] || return 0
	printf '%s' target >"$s16l/role"
}
kill_orphaned_target_exports() { echo "exports killed" >>"$s16l/did"; }
abort_orphaned_source_backup() { echo "backup aborted" >>"$s16l/did"; }
sweep_replaced_disks() { echo "swept" >>"$s16l/did"; }
fo_check() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$s16l/rows"; }
results_row() { echo "$2 $3: ${10}" >>"$s16l/not-run"; }
log_reason() { printf 'the last line of %s' "$1"; }
bench_sync_hint() { printf ' (hint)'; }

# WHAT IS SET ASIDE, BY ITS STAMPS.
s16l_pair
printf '%s\n' "/r/vda.qcow2.vmsync-replaced-111" "/r/vda.qcow2.vmsync-replaced-111_vmsync-cpt-1" "/r/vdb.qcow2.vmsync-replaced-222" >"$s16l/files"
check "one stamp a line for each file that is set aside, in the order of the disks; a delta file that was set aside with its disk gives none" "111|222" \
	"$( (set -euo pipefail; interrupted_reinit_aside_stamps) | tr '\n' '|' | sed 's/|$//')"
check "the target is asked once for each disk, for what is set aside under its name" \
	"$TARGET_HOST ls -1 '/r/vda.qcow2'.vmsync-replaced-* 2>/dev/null || true|$TARGET_HOST ls -1 '/r/vdb.qcow2'.vmsync-replaced-* 2>/dev/null || true" \
	"$(: >"$s16l/asked"; interrupted_reinit_aside_stamps >/dev/null; tr '\n' '|' <"$s16l/asked" | sed 's/|$//')"
check "a target that does not answer: no stamp, and the function ends in order under the bench's own shell options" "|0" \
	"$( (set -euo pipefail; S16L_TARGET=silent interrupted_reinit_aside_stamps); echo "|$?")"
check "a replica whose disks cannot be listed: the target is not asked" 0 \
	"$(: >"$s16l/asked"; S16L_PATHS="" interrupted_reinit_aside_stamps; wc -l <"$s16l/asked" | tr -d ' ')"
check "what the way to the target says beside its answer is not passed on" "111|222|" \
	"$(ssh_host_cmd() { echo "warning: said on the way" >&2; grep -F -- "$(printf '%s' "$2" | sed -n "s/^ls -1 '\\([^']*\\)'.*\$/\\1/p").vmsync-replaced-" "$s16l/files" || true; }; interrupted_reinit_aside_stamps 2>&1 | tr '\n' '|')"
# And what a target makes of that question, asked of this machine.
s16l_r="$WORK/s16l-r"
s16l_noise="$WORK/s16l.noise"
mkdir -p "$s16l_r"
: >"$s16l_r/vda.qcow2"
: >"$s16l_r/vda.qcow2.vmsync-replaced-1700000007"
: >"$s16l_r/vda.qcow2.vmsync-replaced-1700000007_vmsync-cpt-1"
: >"$s16l_r/vdb.qcow2"
: >"$s16l_noise"
check "a disk with a file set aside and a delta file set aside with it gives that one stamp, a disk with nothing set aside gives none: in order, and with nothing else said" "1700000007|0|" \
	"$(ssh_host_cmd() { shift; sh -c "$*"; }; (set -euo pipefail; S16L_PATHS="$s16l_r/vda.qcow2 $s16l_r/vdb.qcow2" interrupted_reinit_aside_stamps | tr '\n' ' ' | sed 's/ $//') 2>"$s16l_noise"; echo "|$?|$(cat "$s16l_noise")")"

# WHAT A REFUSED PROMOTION SAYS OF THE FILES UNDER THE SUFFIX.
# s16l_words LINE -- the check, run on a log that holds LINE: how it ended
s16l_words() {
	: >"$s16l/rows"
	printf '%s\n' "$1" >"$s16l/logs/words.log"
	(
		set -euo pipefail
		interrupted_reinit_refusal_words interrupted-reinit "$s16l/logs/words.log"
	) >/dev/null 2>&1
	# Read on a line of its own, as in s16o_phase: not after `||`.
	local ended=$?
	[ "$ended" = 0 ] || printf 'ended with %s: ' "$ended"
	awk -F'\t' '{ printf "%s", $3 }' "$s16l/rows"
}
check "a refusal that says what the rebuild set aside, and what a disk with no such file is: the check passes" 0 "$(s16l_words "$s16l_refusal$s16l_named")"
check "one that calls those files the complete replica fails" 1 "$(s16l_words "$s16l_refusal$s16l_old")"
check "one that says both fails" 1 "$(s16l_words "$s16l_refusal$s16l_named$s16l_old")"
check "one that does not speak of a disk with no such file fails" 1 \
	"$(s16l_words "$s16l_refusal. What that copy set aside is beside the disks, in the files named with the suffix .vmsync-replaced-$s16l_stamp")"
check "one that speaks of such a disk and not of what was set aside fails" 1 \
	"$(s16l_words "$s16l_refusal. A disk with no such file was not set aside by that copy")"
check "a log that says nothing fails" 1 "$(s16l_words "")"
check "it is recorded for the stage's scenario, under this name" \
	"interrupted-reinit: the refusal says of those files that the rebuild set them aside and no more" \
	"$(s16l_words "$s16l_refusal$s16l_named" >/dev/null; awk -F'\t' '{ print $1 ": " $2 }' "$s16l/rows")"
check "a failed check names the log, what it has to say and what it must not say" \
	"$s16l/logs/words.log has to say 'What that copy set aside is beside the disks' and 'A disk with no such file was not set aside by that copy' and must not say 'complete replica was not destroyed'." \
	"$(s16l_words "" >/dev/null; awk -F'\t' '{ print $4 }' "$s16l/rows" | sed 's/\. A refusal that calls.*$/./')"
check "and ends with the last line of that log" "the last line of $s16l/logs/words.log" \
	"$(s16l_words "" >/dev/null; awk -F'\t' '{ print $4 }' "$s16l/rows" | sed 's/^.*stopped between two disks\. //')"

# AND THE PHASE.
# s16l_phase -- the phase, under the bench's own shell options: what each of
# its checks was given, and how it ended when that was not in order.
# S16L_SETTING is the bench's setting when the phase begins.
s16l_phase() {
	s16l_pair
	(
		set -euo pipefail
		CSV="$s16l/results.csv"
		IR_PROMOTED=no
		REPLACED_DISK_ACTION="${S16L_SETTING:-rename}"
		interrupted_reinit_later_rebuild interrupted-reinit qemu:///system
		printf '%s %s' "$IR_PROMOTED" "$REPLACED_DISK_ACTION" >"$s16l/left"
	) >/dev/null 2>&1
	# Read on a line of its own, as in s16o_phase: not after `||`.
	local ended=$?
	[ "$ended" = 0 ] || printf 'ended with %s: ' "$ended"
	awk -F'\t' '{ printf "%s%s", sep, $3; sep = " " }' "$s16l/rows"
}
# s16l_why NAME -- what the check of that name says when it fails
s16l_why() { awk -F'\t' -v n="$1" '$2 == n { print $4 }' "$s16l/rows"; }
s16l_did() { tr '\n' '|' <"$s16l/did" | sed 's/|$//'; }
s16l_c1="a rebuild that keeps nothing is interrupted and its record names nothing set aside"
s16l_c2="the rebuild after it is interrupted too and has set aside what it found under one stamp"
s16l_c3="the later rebuild leaves the record of the first one as it was"
s16l_c4="the later rebuild says that it keeps that record"
s16l_c5="a promotion is refused and does not name what the later rebuild set aside"
s16l_c6="a rebuild that runs to its end repairs that replica and clears the record"
s16l_steps="sync fault-keeps-nothing -reinit -test=$VMSYNC_TEST_DIE_WRITING_BASE with what is replaced: delete|exports killed|backup aborted|sync fault-sets-aside -reinit -test=$VMSYNC_TEST_DIE_WRITING_BASE with what is replaced: rename|exports killed|backup aborted|on $TARGET_HOST: refuse-promote-later -promote -target-uri qemu:///system -target-domain $TARGET_DOMAIN -promote-mode forced -promoted-by bench-harness|sync heal-later -reinit with what is replaced: rename|swept"

check "a second rebuild that keeps the first one's record, a promotion that is refused without naming what the second set aside, and a rebuild that repairs: all six checks pass" "0 0 0 0 0 0" "$(s16l_phase)"
check "they are recorded for the stage's scenario, under these names" \
	"interrupted-reinit: $s16l_c1|interrupted-reinit: $s16l_c2|interrupted-reinit: $s16l_c3|interrupted-reinit: $s16l_c4|interrupted-reinit: $s16l_c5|interrupted-reinit: $s16l_c6" \
	"$(s16l_phase >/dev/null; awk -F'\t' '{ print $1 ": " $2 }' "$s16l/rows" | tr '\n' '|' | sed 's/|$//')"
check "the first rebuild is told to delete what it replaces and the two after it to set it aside; what each of the two that are killed left running is stopped; the promotion is asked on the target's own libvirt; and what was set aside is swept once the last rebuild has ended well" \
	"$s16l_steps" "$(s16l_phase >/dev/null; s16l_did)"
check "the syncs are of the stage's scenario, and nothing is recorded as not run" "interrupted-reinit|0" \
	"$(s16l_phase >/dev/null; echo "$(cat "$s16l/scenario")|$(wc -l <"$s16l/not-run" | tr -d ' ')")"
check "the bench's setting is what it was when the phase ends, and the replica is not noted as promoted" "no rename" "$(s16l_phase >/dev/null; cat "$s16l/left")"
check "a bench that deletes what is replaced: the second and the third rebuild set aside all the same, and the setting is given back" \
	"0 0 0 0 0 0|$s16l_steps|no delete" "$(echo "$(S16L_SETTING=delete s16l_phase)|$(s16l_did)|$(cat "$s16l/left")")"
check "a delta file that was set aside with a disk is not taken for a second stamp" "0 0 0 0 0 0" "$(S16L_SECOND=with-a-delta-file s16l_phase)"

# The first of the two rebuilds.
s16l_only_heal="sync fault-keeps-nothing -reinit -test=$VMSYNC_TEST_DIE_WRITING_BASE with what is replaced: delete|exports killed|backup aborted|sync heal-later -reinit with what is replaced: rename|swept"
check "a first rebuild whose fault did not fire: its check fails, the checks that rest on it are recorded as not run, and the replica is rebuilt all the same" \
	"1 0|$s16l_only_heal|interrupted-reinit later_rebuild_record_checks: SKIP the two rebuilds did not leave the state the checks are asked of" \
	"$(echo "$(S16L_FIRST=not-fired s16l_phase)|$(s16l_did)|$(cat "$s16l/not-run")")"
check "one that left no record fails it" "1 0" "$(S16L_FIRST=no-record s16l_phase)"
check "one that set the disks aside fails it" "1 0" "$(S16L_FIRST=sets-aside s16l_phase)"
check "one whose record names a stamp fails it, also with nothing set aside" "1 0" "$(S16L_FIRST=names-a-stamp s16l_phase)"
check "one that left a file set aside fails it, also with a record that names none" "1 0" "$(S16L_FIRST=leaves-a-file s16l_phase)"
check "a record that is not a rebuild's fails it" "1 0" "$(S16L_FIRST=full-sync s16l_phase)"
check "that check says the record it found, and the stamps of what is set aside" \
	"the record is '$s16l_first,aside=1766900123' and the stamps of what is set aside are '1766900123 1766900123'." \
	"$(S16L_FIRST=sets-aside s16l_phase >/dev/null; s16l_why "$s16l_c1" | sed 's/\. Wanted:.*$/./')"
check "and names the log of that rebuild, then ends with its last line and the bench's hint" \
	"the fault's own line in $s16l/logs/interrupted-reinit.fault-keeps-nothing.log;|the last line of $s16l/logs/interrupted-reinit.fault-keeps-nothing.log (hint)" \
	"$(S16L_FIRST=not-fired s16l_phase >/dev/null; echo "$(s16l_why "$s16l_c1" | sed -e 's/^.*Wanted: //' -e 's/; the record of a reinit.*$/;/')|$(s16l_why "$s16l_c1" | sed 's/^.*only worth asking of it\. //')")"

# The second.
s16l_no_promotion="sync fault-keeps-nothing -reinit -test=$VMSYNC_TEST_DIE_WRITING_BASE with what is replaced: delete|exports killed|backup aborted|sync fault-sets-aside -reinit -test=$VMSYNC_TEST_DIE_WRITING_BASE with what is replaced: rename|exports killed|backup aborted|sync heal-later -reinit with what is replaced: rename|swept"
check "a second rebuild whose fault did not fire: its check fails, no promotion is asked, the three checks after it are recorded as not run, and the replica is rebuilt" \
	"0 1 0|$s16l_no_promotion|interrupted-reinit later_rebuild_record_checks: SKIP the two rebuilds did not leave the state the checks are asked of" \
	"$(echo "$(S16L_SECOND=not-fired s16l_phase)|$(s16l_did)|$(cat "$s16l/not-run")")"
check "one that set the disks aside under two stamps fails it" "0 1 0" "$(S16L_SECOND=two-stamps s16l_phase)"
check "one that set nothing aside fails it" "0 1 0" "$(S16L_SECOND=nothing-aside s16l_phase)"
check "that check says the stamps it found" "the stamps of what is set aside are '$s16l_stamp 1766900201'." \
	"$(S16L_SECOND=two-stamps s16l_phase >/dev/null; s16l_why "$s16l_c2" | sed 's/\. Wanted:.*$/./')"
check "and names the log of that rebuild, then ends with its last line and the bench's hint" \
	"the fault's own line in $s16l/logs/interrupted-reinit.fault-sets-aside.log|the last line of $s16l/logs/interrupted-reinit.fault-sets-aside.log (hint)" \
	"$(S16L_SECOND=not-fired s16l_phase >/dev/null; echo "$(s16l_why "$s16l_c2" | sed -e 's/^.*Wanted: //' -e 's/ and one stamp for every file.*$//')|$(s16l_why "$s16l_c2" | sed 's/^.*could name by mistake\. //')")"

# The record, and what the second rebuild says of it.
check "a second rebuild that puts its own record in the place of the first one's fails the check on the record, and the one on what it says" "0 0 1 1 0 0" "$(S16L_SECOND=replaces s16l_phase)"
check "with a promotion that then names what it set aside, the three fail: this is a build that replaces the record" "0 0 1 1 1 0" "$(S16L_SECOND=replaces S16L_PROMOTE=names-the-suffix s16l_phase)"
check "one that takes the record away fails the check on the record" "0 0 1 0 0 0" "$(S16L_SECOND=clears s16l_phase)"
check "one that keeps the record and does not say so fails the check on what it says" "0 0 0 1 0 0" "$(S16L_SECOND=says-nothing s16l_phase)"
check "the check on the record says both records, and the suffix the second rebuild set aside under" \
	"before it: '$s16l_first' after it: '$s16l_second'.|'.vmsync-replaced-$s16l_stamp'" \
	"$(S16L_SECOND=replaces s16l_phase >/dev/null; echo "$(s16l_why "$s16l_c3" | sed 's/\. The record is that of.*$/./')|$(s16l_why "$s16l_c3" | grep -o "'\\.vmsync-replaced-[0-9]*'")")"
check "the check on what it says names the log of the second rebuild" "$s16l/logs/interrupted-reinit.fault-sets-aside.log does not say 'keeping it rather than replacing it'." \
	"$(S16L_SECOND=says-nothing s16l_phase >/dev/null; s16l_why "$s16l_c4" | sed 's/\. That line is what.*$/./')"

# The promotion.
check "a promotion that names what the second rebuild set aside as the complete replica fails" "0 0 0 0 1 0" "$(S16L_PROMOTE=names-the-suffix s16l_phase)"
check "one that says the first rebuild deleted, and names that suffix as well, fails" "0 0 0 0 1 0" "$(S16L_PROMOTE=names-it-as-well s16l_phase)"
check "one that does not say that the first rebuild was told to delete fails" "0 0 0 0 1 0" "$(S16L_PROMOTE=not-told s16l_phase)"
check "one that is refused for another reason fails, also where its log speaks of a rebuild told to delete" "0 0 0 0 1 0" "$(S16L_PROMOTE=other-reason s16l_phase)"
check "one that says nothing fails" "0 0 0 0 1 0" "$(S16L_PROMOTE=says-nothing s16l_phase)"
check "one that is not refused fails, whatever it says; the role is put back before the last rebuild, and the replica is not left noted as promoted" \
	"0 0 0 0 1 0|${s16l_steps/|sync heal-later/|role back: role-back-later by qemu:///system|sync heal-later}|no rename" \
	"$(echo "$(S16L_PROMOTE=accepted s16l_phase)|$(s16l_did)|$(cat "$s16l/left")")"
check "a role that does not go back leaves the replica noted as promoted, for the stage's cleanup" "yes rename" \
	"$(S16L_PROMOTE=accepted S16L_ROLE_BACK=fails s16l_phase >/dev/null; cat "$s16l/left")"
check "a promotion that is refused does not have the role put back" 0 "$(s16l_phase >/dev/null; grep -c '^role back' "$s16l/did")"
check "that check says the exit it got, the log, what the log has to say and the suffix it must not name" \
	"exit=0, want a refusal, and $s16l/logs/interrupted-reinit.refuse-promote-later.log has to say 'a full copy of this replica was STARTED and never recorded as finished' and 'told to delete the disks it replaced' and must not name '.vmsync-replaced-$s16l_stamp'." \
	"$(S16L_PROMOTE=accepted s16l_phase >/dev/null; s16l_why "$s16l_c5" | sed 's/\. The files under that suffix.*$/./')"
check "and ends with the last line of that log" "the last line of $s16l/logs/interrupted-reinit.refuse-promote-later.log" \
	"$(S16L_PROMOTE=accepted s16l_phase >/dev/null; s16l_why "$s16l_c5" | sed 's/^.*tells an operator to put them back\. //')"

# The rebuild that runs to its end.
check "a last rebuild that fails: its check fails, and nothing that is set aside is swept" "0 0 0 0 0 1|${s16l_steps%|swept}" \
	"$(echo "$(S16L_HEAL=fails s16l_phase)|$(s16l_did)")"
check "one that ends well and leaves the record: the same" "0 0 0 0 0 1|${s16l_steps%|swept}" \
	"$(echo "$(S16L_HEAL=leaves-the-record s16l_phase)|$(s16l_did)")"
check "one that fails on a replica that carries no record: the same" "0 0 0 0 0 1|${s16l_steps%|swept}" \
	"$(echo "$(S16L_HEAL=fails-with-no-record s16l_phase)|$(s16l_did)")"
check "that check says the exit it got and the record that is left, then ends with the last line of its log and the bench's hint" \
	"exit=1, want 0, and the record after it is '$s16l_first', want none. the last line of $s16l/logs/interrupted-reinit.heal-later.log (hint)" \
	"$(S16L_HEAL=fails s16l_phase >/dev/null; s16l_why "$s16l_c6")"
check "the setting is given back when the last rebuild fails, too" "no delete" "$(S16L_SETTING=delete S16L_HEAL=fails s16l_phase >/dev/null; cat "$s16l/left")"

unset -f $s16l_names interrupted_reinit_refusal_words interrupted_reinit_aside_stamps interrupted_reinit_later_rebuild s16l_pair s16l_phase s16l_why s16l_did s16l_words s16l_gate
eval "$s16l_saved"
if [ -n "$s16l_fault_was" ]; then VMSYNC_TEST_DIE_WRITING_BASE="$s16l_fault_was"; else unset VMSYNC_TEST_DIE_WRITING_BASE; fi
unset TARGET_URI TARGET_DOMAIN TARGET_HOST TARGET_VMSYNC_BIN s16l s16l_names s16l_saved s16l_f s16l_fault_was s16l_first s16l_stamp s16l_second s16l_fired s16l_kept s16l_armed s16l_refusal s16l_deleted s16l_named s16l_old s16l_r s16l_noise s16l_dry s16l_gate_line s16l_steps s16l_only_heal s16l_no_promotion s16l_c1 s16l_c2 s16l_c3 s16l_c4 s16l_c5 s16l_c6


unset -f s1619_real s1619_code s1619_line s1619_between s16_fake_sweep s16_gate s16_count_fatal s19_gate
unset stage16 stage19 s16_swept s16_gate_line

echo
echo "=== stage 10: a restore asked of a replica that carries the record of a copy that did not end ==="

# A restore writes replica_incomplete before it swaps a disk. Asked of a
# replica that already carries one, it has to keep that one: the stage plants a
# record, reads the restore's assessment, and puts the replica's metadata back.
# Where the stage asks is pinned in its text; what it asks is a function of its
# own, run here against a played target.
s10k_stage="$(extract "$BENCH" stage_restore | grep -v '^[[:space:]]*#')"
s10k_at() { printf '%s\n' "$s10k_stage" | grep -n -- "$1" | sed -n '1s/:.*//p'; }
check "the stage asks once" 1 "$(printf '%s\n' "$s10k_stage" | grep -c '^	restore_assessment_keeps_record "\$sc" "\$rp_old"$')"
check "after it has seen that an assessment leaves the replica's metadata as it was, and before it promotes the replica" yes \
	"$([ "$(s10k_at 'the assessment leaves replication metadata untouched')" -lt "$(s10k_at '^	restore_assessment_keeps_record ')" ] && [ "$(s10k_at '^	restore_assessment_keeps_record ')" -lt "$(s10k_at 'a restore is refused on a promoted domain')" ] && echo yes || echo no)"
check "and a dry run records the check as one that did not run" 1 \
	"$(printf '%s\n' "$s10k_stage" | grep -c '^		fo_check "\$sc" "a restore keeps the record of a copy that did not end and its assessment says so" 0$')"

s10k_names="vmsync_meta_set_field vmsync_meta_restore vmsync_meta_field vmsync_verb fo_check results_row warn log_reason replica_incomplete"
s10k_saved=""
for s10k_f in $s10k_names; do
	s10k_saved="$s10k_saved$(declare -f "$s10k_f" || true)
"
done
eval "$(extract "$BENCH" replica_incomplete)"
eval "$(extract "$BENCH" restore_assessment_keeps_record)"
TARGET_URI=qemu+ssh://root@target/system
TARGET_DOMAIN=s10-tgt
VMSYNC_METADATA_URI=http://vmsync.org/xmlns/libvirt/domain/1.0
s10k="$WORK/s10k"
mkdir -p "$s10k/logs"
s10k_planted="verb=reinit,at=1700000000,action=bench-planted,host=hv-a,aside=1700000000"
s10k_was="<vmsync><last_checkpoint id=\"vmsync-cpt-1\"/></vmsync>"
s10k_kept="    replica_incomplete       $s10k_planted  (already on this replica: a full copy into it did not end. Kept while the disks are being swapped, so a restore that dies half-way cannot be promoted; withdrawn once every disk is in place)"
s10k_own="    replica_incomplete       verb=restore,at=1766900300,host=target,aside=1766900300  (set while the disks are being swapped, so a restore that dies half-way cannot be promoted; withdrawn once every disk is in place)"
# S10_PLANT: refused when the replica's metadata cannot be edited
vmsync_meta_set_field() {
	echo "plant $3=$4 on $2 by $1" >>"$s10k/did"
	[ "${S10_PLANT:-takes}" = takes ] || return 1
	printf '%s' "$4" >"$s10k/record"
	printf '%s\n' "$s10k_was"
}
# S10_BACK: fails when the metadata does not go back
vmsync_meta_restore() {
	echo "back $3 on $2 by $1" >>"$s10k/did"
	[ "${S10_BACK:-takes}" = takes ] || return 0
	: >"$s10k/record"
}
vmsync_meta_field() {
	case "$3" in
	replica_incomplete) cat "$s10k/record" ;;
	esac
}
# The assessment, by what its replica_incomplete row shows: S10_ASSESS.
vmsync_verb() {
	echo "verb ${*:2}" >>"$s10k/did"
	echo "$1" >"$s10k/scenario"
	RUN_LOG="$s10k/logs/$1.$2.log"
	case "${S10_ASSESS:-keeps}" in
	keeps) echo "$s10k_kept" >"$RUN_LOG" ;;
	keeps-and-fails)
		echo "$s10k_kept" >"$RUN_LOG"
		return 1
		;;
	own) echo "$s10k_own" >"$RUN_LOG" ;;
	both) printf '%s\n' "$s10k_kept" "$s10k_own" >"$RUN_LOG" ;;
	not-said) echo "    replica_incomplete       $s10k_planted  (set while the disks are being swapped, so a restore that dies half-way cannot be promoted; withdrawn once every disk is in place)" >"$RUN_LOG" ;;
	another) echo "${s10k_kept/action=bench-planted/action=9f3c1a2b4d5e6f70}" >"$RUN_LOG" ;;
	nothing) : >"$RUN_LOG" ;;
	esac
}
fo_check() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "${4:-}" >>"$s10k/rows"; }
results_row() { echo "$2 $3: ${10}" >>"$s10k/not-run"; }
warn() { echo "$*" >>"$s10k/warned"; }
log_reason() { printf 'the last line of %s' "$1"; }
# s10k_run -- the function, under the bench's own shell options: what each of
# its checks was given, and how it ended when that was not in order.
# S10_SOURCE_HOST: unset for a bench whose conf names no source host
s10k_run() {
	: >"$s10k/record"
	: >"$s10k/did"
	: >"$s10k/rows"
	: >"$s10k/not-run"
	: >"$s10k/warned"
	(
		set -euo pipefail
		CSV="$s10k/results.csv"
		[ "${S10_SOURCE_HOST-hv-a}" = "" ] || SOURCE_HOST="${S10_SOURCE_HOST-hv-a}"
		restore_assessment_keeps_record restore 1766899000-vmsync-cpt-2612290917-d774-000004
	) >/dev/null 2>&1
	# Read on a line of its own, as in s16o_phase: not after `||`.
	local ended=$?
	[ "$ended" = 0 ] || printf 'ended with %s: ' "$ended"
	awk -F'\t' '{ printf "%s%s", sep, $3; sep = " " }' "$s10k/rows"
}
s10k_why() { awk -F'\t' -v n="$1" 'NR == n { print $4 }' "$s10k/rows"; }
s10k_did() { tr '\n' '|' <"$s10k/did" | sed 's/|$//'; }
s10k_steps="plant replica_incomplete=$s10k_planted on $TARGET_DOMAIN by $TARGET_URI|verb assess-marked -restore-restore-point 1766899000-vmsync-cpt-2612290917-d774-000004|back $s10k_was on $TARGET_DOMAIN by $TARGET_URI"

check "an assessment that shows the planted record as already on the replica, and a record that is taken off again: both checks pass" "0 0" "$(s10k_run)"
check "they are recorded for the stage's scenario, under these names" \
	"restore: a restore keeps the record of a copy that did not end and its assessment says so|restore: the record planted for that assessment is taken off again" \
	"$(s10k_run >/dev/null; awk -F'\t' '{ print $1 ": " $2 }' "$s10k/rows" | tr '\n' '|' | sed 's/|$//')"
check "the record of a rebuild is planted on the replica, the restore of the stage's restore point is assessed and not carried out, and the replica's metadata is put back as it was" \
	"$s10k_steps|restore" "$(s10k_run >/dev/null; echo "$(s10k_did)|$(cat "$s10k/scenario")")"
check "a bench whose conf names no source host plants a record all the same" \
	"plant replica_incomplete=${s10k_planted/host=hv-a/host=source} on $TARGET_DOMAIN by $TARGET_URI" \
	"$(S10_SOURCE_HOST="" S10_ASSESS=nothing s10k_run >/dev/null; sed -n 1p "$s10k/did")"
check "an assessment that ends badly and shows the record as kept passes: what it printed is what counts, and the function goes on" "0 0|$s10k_steps" \
	"$(echo "$(S10_ASSESS=keeps-and-fails s10k_run)|$(s10k_did)")"
check "an assessment that shows a record of the restore's own fails" "1 0" "$(S10_ASSESS=own s10k_run)"
check "one that shows both fails" "1 0" "$(S10_ASSESS=both s10k_run)"
check "one that shows the planted record without saying that it was already there fails" "1 0" "$(S10_ASSESS=not-said s10k_run)"
check "one that shows another record as already there fails" "1 0" "$(S10_ASSESS=another s10k_run)"
check "one that shows nothing fails" "1 0" "$(S10_ASSESS=nothing s10k_run)"
check "the metadata is put back whatever the assessment showed" "$s10k_steps" "$(S10_ASSESS=own s10k_run >/dev/null; s10k_did)"
check "that check names the log, the record it has to show and what it must not show" \
	"$s10k/logs/restore.assess-marked.log has to show '$s10k_planted' in its replica_incomplete row as 'already on this replica' and must not show a record of the restore's own there." \
	"$(S10_ASSESS=own s10k_run >/dev/null; s10k_why 1 | sed 's/\. A restore that writes its own record.*$/./')"
check "and ends with the last line of that log" "the last line of $s10k/logs/restore.assess-marked.log" \
	"$(S10_ASSESS=own s10k_run >/dev/null; s10k_why 1 | sed 's/^.*as what to put back\. //')"
check "a record that stays after the metadata was put back fails the second check" "0 1" "$(S10_BACK=fails s10k_run)"
check "which says the record that is left, and how to take it off" \
	"replica_incomplete is '$s10k_planted' after the fixture was put back and every promotion of this replica is refused while it stands. Take it off by hand: virsh metadata $TARGET_DOMAIN --uri $VMSYNC_METADATA_URI --config --edit" \
	"$(S10_BACK=fails s10k_run >/dev/null; s10k_why 2)"
check "a replica whose metadata cannot be edited: no assessment is asked, nothing is put back, no check is recorded, and the function ends in order" \
	"|plant replica_incomplete=$s10k_planted on $TARGET_DOMAIN by $TARGET_URI" "$(echo "$(S10_PLANT=refused s10k_run)|$(s10k_did)")"
check "it is recorded as not run, and said" \
	"restore restore_keeps_a_record: SKIP the record could not be planted|SKIP: could not give $TARGET_DOMAIN a replica_incomplete record to assess a restore over, so nothing here says that a restore keeps one" \
	"$(S10_PLANT=refused s10k_run >/dev/null; echo "$(cat "$s10k/not-run")|$(cat "$s10k/warned")")"

unset -f $s10k_names restore_assessment_keeps_record s10k_at s10k_run s10k_why s10k_did
eval "$s10k_saved"
unset TARGET_URI TARGET_DOMAIN VMSYNC_METADATA_URI s10k s10k_stage s10k_names s10k_saved s10k_f s10k_planted s10k_was s10k_kept s10k_own s10k_steps


echo
echo "=== stage 20: the rename it forces, and the copies it must not leave ==="

# WHAT THIS SECTION IS FOR. Stage 20 forces -replaced-disk-action=rename for its
# whole body, as a safety net rather than as something it reads: every assertion
# in it is about a refusal holding, and under `delete` a refusal that did not
# hold would have the reinit remove the replica's disks outright -- destroying
# both the thing the stage checks was not destroyed and the fixture every later
# stage inherits.
#
# The cost went unpaid. Two of its reinits are expected to SUCCEED, each
# displacing a full-size copy of every replica disk, and nothing removed them --
# so the copies accumulated on the target and the first exact-aside-count
# assertion downstream failed against stage 20's leftovers rather than against
# anything vmsync had done.
#
# The trap is driven with the REAL trap line and the old one, because what it
# has to get right is firing on the stage's early returns -- and a pin on the
# source text cannot tell which of the two lines does that.
#
# THE DRY-RUN BRANCH IS CUT OUT FIRST, and that is not tidiness. It repeats
# every sync call this stage makes, at a deeper indent, so a bare count or a
# first-match line number taken over the whole function measures against the
# branch that runs nothing -- which is how "the sweep comes after the baseline"
# first passed here while comparing the dry run's baseline against the real
# path's sweep.
stage20="$(extract "$BENCH" stage_reinit_order | awk '
	/^\tif \[ "\$DRY_RUN" = yes \]; then/ { skip = 1 }
	skip && /^\tfi$/ { skip = 0; next }
	!skip { print }
')"
s20_code() { printf '%s' "$1" | grep -v '^[[:space:]]*#'; }
s20_line() { s20_code "$1" | grep -n -- "$2" | sed -n '1s/:.*//p'; }
s20_before() {
	local a b
	a="$(s20_line "$stage20" "$1")"
	b="$(s20_line "$stage20" "$2")"
	if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then printf 'yes'; else printf 'no'; fi
}

# --- what the stage's own text has to say ----------------------------------
check "the stage still forces rename for its body" 1 \
	"$(s20_code "$stage20" | grep -c '^	REPLACED_DISK_ACTION=rename$')"
check "the trap sweeps as well as restoring the knob" 1 \
	"$(s20_code "$stage20" | grep -c "trap \"REPLACED_DISK_ACTION='\$saved_action'; sweep_replaced_disks || true\" RETURN")"
check "the baseline's own displaced set is swept too" 1 \
	"$(s20_code "$stage20" | grep -c '^	sweep_replaced_disks$')"
# ANCHORED, both ends. The trap line carries the words sweep_replaced_disks too
# and sits well above the body's call, so an unanchored pattern finds the trap
# and every ordering check below reads as satisfied whatever the body does --
# which is how two of them first passed here.
s20_body_sweep='^[[:space:]]*sweep_replaced_disks$'
# Before the paused boot, so a full-size set per disk does not sit on the target
# through it and the three reinits after it.
check "and swept before the replica is booted" yes \
	"$(s20_before "$s20_body_sweep" 'start "\$TARGET_DOMAIN" --paused')"
check "the sweep comes after the baseline that makes the set" yes \
	"$(s20_before 'bench_sync "\$sc" baseline -reinit' "$s20_body_sweep")"
# The last reinit is the one the trap exists for: it runs after every assertion,
# so there is no body statement left to sweep it.
check "the closing reinit is still there for the trap to clean up after" 1 \
	"$(s20_code "$stage20" | grep -c 'bench_sync "\$sc" repaired -reinit')"
check "and nothing sweeps after it in the body" no \
	"$(s20_before 'bench_sync "\$sc" repaired -reinit' "$s20_body_sweep")"

# --- the trap has to fire on every way out ---------------------------------
#
# Stage 20 returns early in three places AFTER the baseline has displaced a set:
# a baseline that failed, a source with no checkpoints to protect, and the end.
# A sweep written into the body alone would cover only the last.
s20_swept="$WORK/s20.swept"
s20_fake_sweep() { printf 'swept\n' >>"$s20_swept"; }
s20_trap_body() {
	# $1 yes = the fixed trap line, no = the old one. $2 = which return to take.
	local saved_action=delete
	REPLACED_DISK_ACTION=rename
	if [ "$1" = yes ]; then
		# shellcheck disable=SC2064
		trap "REPLACED_DISK_ACTION='$saved_action'; s20_fake_sweep || true" RETURN
	else
		# shellcheck disable=SC2064
		trap "REPLACED_DISK_ACTION='$saved_action'" RETURN
	fi
	s20_fake_sweep
	[ "$2" = baseline-failed ] && return 0
	[ "$2" = no-checkpoints ] && return 0
	return 0
}
s20_exits() {
	: >"$s20_swept"
	s20_trap_body "$1" "$2" >/dev/null 2>&1 || true
	wc -l <"$s20_swept" | tr -d '[:space:]'
}

check "the fixed trap sweeps on a failed baseline" 2 "$(s20_exits yes baseline-failed)"
check "and on a source with no checkpoints to protect" 2 "$(s20_exits yes no-checkpoints)"
check "and at the end of a stage that ran to completion" 2 "$(s20_exits yes end)"
check "the old trap line left every one of them behind" 1 "$(s20_exits no baseline-failed)"
check "including the ordinary end" 1 "$(s20_exits no end)"
check "and it restores the knob either way" delete "$(s20_exits yes end >/dev/null; printf '%s' "$REPLACED_DISK_ACTION")"

# --- and it must not be able to end the run ---------------------------------
#
# errexit is live inside a trap body and the dispatcher's `|| stage_rc=$?` does
# not reach it. This is the shape that once ended a 42-minute run from stage
# 28's teardown before any verdict was written.
s20_sweep_fatal() {
	(
		set -e
		failing_sweep() { return 1; }
		inner() {
			if [ "$1" = yes ]; then
				trap 'failing_sweep || true' RETURN
			else
				trap 'failing_sweep' RETURN
			fi
			return 0
		}
		inner "$1"
		printf 'survived'
	)
}
check "a failing sweep in the trap cannot end the run" survived "$(s20_sweep_fatal yes 2>/dev/null)"
check "and without the guard it would" "" "$(s20_sweep_fatal no 2>/dev/null)"

unset -f s20_code s20_line s20_before s20_fake_sweep s20_trap_body s20_exits s20_sweep_fatal
unset stage20 s20_swept s20_body_sweep REPLACED_DISK_ACTION


echo
echo "=== stage 28: the disk it plants, and giving it back ==="

# THE RUN THIS SECTION COMES FROM. A --stages all run on an agentless fixture
# ended at stage 28 with no per-stage verdict, no BENCH RESULT banner and no
# report -- 42 minutes of work and no verdict at all -- because the stage's
# teardown trap re-entered on the stage's own `return 0`, its bare detach
# failed a second time, and errexit inside a trap body is not covered by the
# dispatcher's `stage_ignore_disk || stage_rc=$?`. The disk it could not detach
# then sat in the source's LIVE definition, where it refuses every sync in the
# run AND the next one, since only a stop clears a live-only entry.
#
# Three fixes, tested together because they are one chain: do not plant a disk
# this fixture cannot give back (ignore_disk_plantable); when the detach leaves
# one anyway and the operator allows it, clear it with a stop
# (ignore_disk_clear_live_leftover); and never let the teardown end the run.
#
# The two gates are extracted and driven directly, because what they have to
# get right is a decision. The trap is reproduced with the REAL body and both
# the fixed and the old trap line, because what it has to get right is
# surviving -- and a test that only pins the source text could not tell which
# of the two lines actually saves the run.
eval "$(extract "$BENCH" ignore_disk_plantable)"
eval "$(extract "$BENCH" ignore_disk_clear_live_leftover)"
eval "$(extract "$COMMON" domain_agent_channel)"

s28_calls="$WORK/s28.calls"
SOURCE_URI=qemu:///s28
SOURCE_DOMAIN=s28-dom
SOURCE_HOST=s28host
SOURCE_LOCAL=yes
# Set here because bench.sh validates and defaults it at startup, so the clear
# can read it bare -- which is also why that startup guard is pinned above.
SOURCE_SHUTDOWN_WAIT_SECONDS=120

# Every virsh verb this section drives, recorded in a FILE: source_nonqcow_devs
# and dom_state are both captured in `$(...)`, so a variable recorder would die
# with the subshell that wrote it.
s28_virsh_uri() {
	local _uri="$1" verb="$2"
	shift 2
	printf '%s %s\n' "$verb" "$*" >>"$s28_calls"
	case "$verb" in
	domstate) printf '%s' "$S28_STATE" ;;
	dumpxml)
		case "$1" in
		--inactive)
			# The persistent document. A leftover that is in BOTH is one a
			# restart would not clear, which is the case the clear declines.
			[ "$S28_PERSISTENT" = yes ] && printf "<domain><disk><target dev='vdz'/></disk></domain>"
			;;
		*)
			case "$S28_CHANNEL" in
			unreadable) return 1 ;;
			yes) printf "<domain><channel><target name='org.qemu.guest_agent.0'/></channel></domain>" ;;
			*) printf '<domain></domain>' ;;
			esac
			;;
		esac
		;;
	destroy)
		S28_STATE=shutoff
		S28_LIVE=no
		;;
	start) S28_STATE=running ;;
	detach-disk) return "$S28_DETACH_RC" ;;
	domblklist)
		# virsh --details' own four-column table, header and rule included, so
		# domain_disk_devs' awk is driven by the shape it really parses: the
		# header's second field is "Device" and the rule has only one field, and
		# both must fall out of `$2 == "disk" && $3 != ""` on their own.
		printf ' Type   Device   Target   Source\n'
		printf -- ' ---------------------------------------\n'
		printf ' file   disk     vda      /src/vda.qcow2\n'
		[ "$S28_LIVE" = yes ] && printf ' file   disk     %s       /src/planted\n' "$IGNORE_DISK_PLANTED"
		;;
	esac
	return 0
}

# --- ignore_disk_plantable: two reasons to stand down, told apart -----------
#
# THE SHUT-OFF ARM IS HERE BECAUSE A LIVE RUN REFUTED THE OBVIOUS DESIGN. A
# shut-off source looks like the easy way out -- the attach and the detach are
# both config-only, so no guest is needed -- but vmsync refuses an inactive
# source before it looks at any disk, and the stage then reported six failures
# that were all the fixture being down, with 28a asserting the wrong refusal.
# So "not running" is its own answer, not a way past the detach problem.
s28_plantable() {
	S28_STATE="$1" S28_CHANNEL="$2" PROBE_MAY_STOP_SOURCE="$3"
	local rc=0
	ignore_disk_plantable || rc=$?
	case "$rc" in
	0) printf 'go' ;;
	1) printf 'cannot-detach' ;;
	2) printf 'not-running' ;;
	*) printf 'rc%s' "$rc" ;;
	esac
}
eval 'virsh_uri() { s28_virsh_uri "$@"; }'
eval "$(extract "$COMMON" dom_state)"

check "a shut-off source is not something this stage can use" not-running \
	"$(s28_plantable shutoff yes yes)"
check "nor a paused one, whatever else is true of it" not-running \
	"$(s28_plantable paused yes yes)"
check "a running source with an agent channel is fine" go \
	"$(s28_plantable running yes no)"
check "a running source with neither cannot give the disk back" cannot-detach \
	"$(s28_plantable running no no)"
check "unless PROBE_MAY_STOP_SOURCE=yes lets the teardown stop it" go \
	"$(s28_plantable running no yes)"
# rc 2 from domain_agent_channel is not a yes. A definition that cannot be read
# is not evidence of a guest, and treating it as one is how the stage came to
# plant on a fixture that could never give the disk back.
check "an unreadable definition is not taken for a guest" cannot-detach \
	"$(s28_plantable running unreadable no)"
check "and still defers to the knob" go \
	"$(s28_plantable running unreadable yes)"
S28_STATE=paused S28_CHANNEL=no PROBE_MAY_STOP_SOURCE=no
ignore_disk_plantable || true
check "it reports the state it saw, for the stand-down message" paused \
	"$IGNORE_DISK_PLANT_STATE"

# --- ignore_disk_clear_live_leftover: a stop, but only when allowed -------
s28_clear() {
	S28_STATE=running S28_LIVE=yes IGNORE_DISK_PLANTED=vdz
	S28_PERSISTENT="$1" PROBE_MAY_STOP_SOURCE="$2" S28_GRACEFUL="$3"
	: >"$s28_calls"
	if ignore_disk_clear_live_leftover; then printf 'cleared'; else printf 'declined'; fi
}
# The leftover is read through the REAL chain, not stubbed past it. What the
# restore has to get right is that it asks a question about the DEV and not
# about the format: stage 28 plants a raw disk and a qcow2 one over its life,
# and the format-aware reader it used to call reports a qcow2 plant as detached
# the moment it is attached. Stubbing source_dev_attached would hide exactly
# that, so the stub goes one level down, at virsh.
eval "$(extract "$BENCH" source_dev_attached)"
eval "$(extract "$BENCH" domain_disk_devs)"
graceful_shutdown() {
	SHUTDOWN_WAITED=7
	[ "$S28_GRACEFUL" = yes ] || return 1
	S28_STATE=shutoff
	S28_LIVE=no
	return 0
}
s28_did() { grep -c "^$1" "$s28_calls"; }

# --- source_dev_attached: a question about the dev, not about the format ----
#
# Driven directly as well as through the restore, because the restore only ever
# asks it about the one dev it planted -- which cannot show that the reader
# matches a WHOLE dev. Without -x, a stage planting at `vd` would read the
# fixture's own `vda` as its plant and detach somebody else's disk.
s28_attached() {
	S28_LIVE="$1" IGNORE_DISK_PLANTED="$2"
	if source_dev_attached "$3"; then printf 'attached'; else printf 'gone'; fi
}
check "a planted qcow2 disk reads as attached" attached "$(s28_attached yes vdy vdy)"
check "and a raw one reads the same way, through the same reader" attached "$(s28_attached yes vdz vdz)"
check "the fixture's own disk is seen whether or not anything is planted" attached \
	"$(s28_attached no vdz vda)"
check "a dev the domain does not carry reads as gone" gone "$(s28_attached yes vdz vdq)"
check "and a dev that is merely a prefix of a real one is not a match" gone \
	"$(s28_attached yes vdz vd)"

check "without the knob it declines" declined "$(s28_clear no no yes)"
check "and stops nothing" 0 "$(s28_did destroy)"
check "and does not even ask the domain to shut down" 0 "$(s28_did domstate)"
# A leftover in the persistent document comes back with the domain, so a stop
# would cost an outage and fix nothing.
check "a persistent leftover is not worth a stop" declined "$(s28_clear yes yes yes)"
check "and nothing was stopped for it" 0 "$(s28_did destroy)"

check "a live-only leftover clears on a graceful stop" cleared "$(s28_clear no yes yes)"
check "and no destroy was needed" 0 "$(s28_did destroy)"
check "and the domain was started again" 1 "$(s28_did start)"
# The fixture that gets here has no guest to answer ACPI -- a guest that could
# answer would have acknowledged the unplug -- so the escalation is the path
# that actually runs on this rig.
check "a guest that cannot answer ACPI is destroyed instead" cleared "$(s28_clear no yes no)"
check "and that is one destroy, announced" 1 "$(s28_did destroy)"
check "and it is started again afterwards too" 1 "$(s28_did start)"

# It owns getting the domain back even when the clear failed: a source left
# shut off fails every later stage for a reason unrelated to what they test.
S28_STATE=running S28_LIVE=yes S28_PERSISTENT=no PROBE_MAY_STOP_SOURCE=yes S28_GRACEFUL=no
IGNORE_DISK_PLANTED=vdz
: >"$s28_calls"
s28_stuck_clear() {
	# A stop that does not clear it: the disk is still in the live document
	# afterwards, which is the one outcome that must still report failure.
	S28_STATE=running S28_LIVE=yes IGNORE_DISK_PLANTED=vdz
	if ignore_disk_clear_live_leftover; then printf 'cleared'; else printf 'declined'; fi
}
s28_virsh_uri_keep() {
	local verb="$2"
	shift 2
	printf '%s %s\n' "$verb" "$*" >>"$s28_calls"
	case "$verb" in
	domstate) printf '%s' "$S28_STATE" ;;
	dumpxml) printf '<domain></domain>' ;;
	destroy) S28_STATE=shutoff ;;
	start) S28_STATE=running ;;
	# The disk this stub is named for: it survives the stop, which is the one
	# case the clear has to report as a failure rather than a success. Printed
	# unconditionally, unlike the other stub's, because nothing here is allowed
	# to make it go away.
	domblklist)
		printf ' Type   Device   Target   Source\n'
		printf -- ' ---------------------------------------\n'
		printf ' file   disk     vda      /src/vda.qcow2\n'
		printf ' file   disk     %s       /src/planted\n' "$IGNORE_DISK_PLANTED"
		;;
	esac
	return 0
}
eval 'virsh_uri() { s28_virsh_uri_keep "$@"; }'
check "a stop that does not clear it still reports failure" declined "$(s28_stuck_clear)"
check "and the domain is running again regardless" 1 "$(s28_did start)"
eval 'virsh_uri() { s28_virsh_uri "$@"; }'

# --- the teardown must never end the run ----------------------------------
#
# THE DEFECT, reproduced with the real body and both trap lines. errexit is
# live inside a trap body and the dispatcher's `|| stage_rc=$?` does not reach
# it, so the bare detach on the body's first line ended the script. `|| true`
# on the INVOCATION suspends errexit for the whole body, which is why the body
# also finishes and reports -- without it the warn never even printed, which is
# exactly what the failing run looked like.
eval "$(extract "$BENCH" ignore_disk_restore)"
s28_teardown() {
	# $1 yes = the fixed trap line, no = the old one. In a subshell so the
	# fatal arm cannot take the suite with it.
	(
		set -euo pipefail
		S28_DETACH_RC=1 S28_LIVE=yes S28_PERSISTENT=no
		PROBE_MAY_STOP_SOURCE=no
		IGNORE_DISK_PLANTED=vdz
		IGNORE_DISK_FILE=/tmp/s28.raw
		CSV="$WORK/s28.csv"
		warn() { printf 'warned\n' >>"$s28_calls"; }
		run_shell_on() { return 0; }
		staged() {
			if [ "$1" = yes ]; then
				trap 'ignore_disk_restore || true' RETURN
			else
				trap 'ignore_disk_restore' RETURN
			fi
			return 0
		}
		staged "$1"
		printf 'survived'
	)
}
: >"$s28_calls"
check "the fixed trap line lets the run continue" survived "$(s28_teardown yes 2>/dev/null)"
check "and the body ran to its warning" 1 "$(s28_did warned)"
: >"$s28_calls"
check "the old trap line killed it" "" "$(s28_teardown no 2>/dev/null)"
check "and killed it before the warning, as the failing run showed" 0 "$(s28_did warned)"

# --- the source text, so deleting a fix is a failure ----------------------
stage28="$(extract "$BENCH" stage_ignore_disk)"
restore28="$(extract "$BENCH" ignore_disk_restore)"
# Comment lines stripped first: this stage's prose names the very functions and
# phases the order pins look for, so an unstripped grep matches the commentary
# rather than the code.
s28_code() { printf '%s' "$1" | grep -v '^[[:space:]]*#'; }
s28_line() { s28_code "$1" | grep -n -- "$2" | sed -n '1s/:.*//p'; }

check "the teardown trap cannot end the run" 1 \
	"$(s28_code "$stage28" | grep -c "trap 'ignore_disk_restore || true' RETURN EXIT")"
check "and the tail clears RETURN as well as EXIT, so it runs once" 1 \
	"$(s28_code "$stage28" | grep -c '^	trap - RETURN EXIT$')"
check "the plant is gated on being able to give the disk back" 1 \
	"$(s28_code "$stage28" | grep -c 'ignore_disk_plantable || plant_rc=\$?')"
check "the gate is called bare, so its state reaches the message" 0 \
	"$(s28_code "$stage28" | grep -c '\$(ignore_disk_plantable')"
check "the gate runs before anything is planted" yes \
	"$([ "$(s28_line "$stage28" 'ignore_disk_plantable')" -lt "$(s28_line "$stage28" 'qemu-img create -f raw')" ] && echo yes || echo no)"
# The two stand-downs are separate branches with separate rows, so a reader of
# report.md can tell "the fixture was down" from "the fixture could not give
# the disk back" without going to the log.
check "a source that is not running stands down on its own branch" 1 \
	"$(s28_code "$stage28" | grep -c 'if \[ "\$plant_rc" = 2 \]; then')"
# Anchored on the closing quote: the stage has a SECOND not-running row, for the
# state it re-reads after the aside phase, and a bare match would count both and
# so pass with either one deleted.
check "and says so in the row" 1 \
	"$(s28_code "$stage28" | grep -c 'SKIP source domain not running"')"
check "while an undetachable one says that instead" 1 \
	"$(s28_code "$stage28" | grep -c 'SKIP the fixture cannot give a planted disk back')"
check "the teardown tries a stop before it gives up" 1 \
	"$(s28_code "$restore28" | grep -c 'ignore_disk_clear_live_leftover || true')"

# The second-run checks. The replica's definition is rebuilt from the SOURCE's
# live XML on every successful sync, so an exclusion is re-applied each run
# rather than inherited -- which is why run 2 needs asserting at all.
check "a second -ignore-disk run is exercised" 1 \
	"$(s28_code "$stage28" | grep -c 'bench_sync "\$sc" ignored-again -ignore-disk="\$dev"')"
check "a second -drop-disk run is exercised" 1 \
	"$(s28_code "$stage28" | grep -c 'bench_sync "\$sc" dropped-again -drop-disk="\$dev"')"
check "and a run with the flag withdrawn" 1 \
	"$(s28_code "$stage28" | grep -c 'bench_sync "\$sc" withdrawn$')"
check "the second ignore run comes after the first" yes \
	"$([ "$(s28_line "$stage28" 'ignored -ignore-disk')" -lt "$(s28_line "$stage28" 'ignored-again')" ] && echo yes || echo no)"
check "the withdrawal comes after the drop it withdraws" yes \
	"$([ "$(s28_line "$stage28" 'dropped-again')" -lt "$(s28_line "$stage28" 'withdrawn')" ] && echo yes || echo no)"

# THE VACUOUS-CHECK FIXES. Each of these reads a field that is empty both when
# vmsync moved the record and when vmsync writes no record at all, so each has
# to assert the OTHER field in the same breath or it passes against an engine
# that records nothing -- which is precisely what it did against the build that
# was on the bench host.
check "the move check cannot pass on two empty fields" 1 \
	"$(s28_code "$stage28" | grep -c 'if \[ -z "\$meta" \] && \[ "\$dropped_rec" = "\$dev" \]; then')"
check "and the withdrawal check reads both fields too" 1 \
	"$(s28_code "$stage28" | grep -c 'if \[ "\$dropped_rec" = "\$dev" \] && \[ -z "\$meta" \]; then')"
check "the ignore run asserts dropped_disks stays empty" 1 \
	"$(s28_code "$stage28" | grep -c 'and records nothing in dropped_disks')"

unset -f virsh_uri source_dev_attached domain_disk_devs s28_attached graceful_shutdown s28_virsh_uri s28_virsh_uri_keep s28_plantable s28_clear s28_did s28_teardown s28_stuck_clear s28_code s28_line ignore_disk_plantable ignore_disk_clear_live_leftover ignore_disk_restore dom_state domain_agent_channel
unset SOURCE_URI SOURCE_DOMAIN SOURCE_HOST SOURCE_LOCAL PROBE_MAY_STOP_SOURCE


echo
echo "=== stage 28's plant: saying why the attach failed, in C ==="

# WHAT THIS SECTION IS FOR. A run stood down with the row "could not attach the
# raw disk: erreur interne : Plus d'emplacements PCI disponibles" and nothing
# else. Two separate defects produced that: the hint beside it was appended to
# the warn only, so report.md -- the thing that survives the run -- carried a
# translated libvirt string and no fix; and the only hint that existed matched
# on *hotplug*, which that refusal is not and which no localized daemon would
# have matched anyway. Both halves are pinned here.
eval "$(extract "$BENCH" source_pcie_ports_full)"
SOURCE_URI=stub
SOURCE_DOMAIN=stub

# The topology that produced the refusal, reduced to what decides it: root
# ports at 1, 2 and 9, a pcie-to-pci-bridge at index 8 sitting ON root port 1,
# and a device in every port.
cat >"$WORK/pci-full.xml" <<'XML'
<domain><devices>
  <controller type='pci' index='0' model='pcie-root'/>
  <controller type='pci' index='1' model='pcie-root-port'><address type='pci' bus='0x00' slot='0x02' function='0x0'/></controller>
  <controller type='pci' index='2' model='pcie-root-port'><address type='pci' bus='0x00' slot='0x02' function='0x1'/></controller>
  <controller type='pci' index='8' model='pcie-to-pci-bridge'><address type='pci' bus='0x01' slot='0x00' function='0x0'/></controller>
  <controller type='pci' index='9' model='pcie-root-port'><address type='pci' bus='0x00' slot='0x02' function='0x7'/></controller>
  <disk><target dev='vda' bus='virtio'/><address type='pci' bus='0x02' slot='0x00' function='0x0'/></disk>
  <disk><target dev='vdb' bus='virtio'/><address type='pci' bus='0x09' slot='0x00' function='0x0'/></disk>
</devices></domain>
XML
# The bench fixture's shape: two root ports, one spare. This is why the plant
# works on the bench host and not on the one that reported the refusal.
cat >"$WORK/pci-free.xml" <<'XML'
<domain><devices>
  <controller type='pci' index='0' model='pcie-root'/>
  <controller type='pci' index='1' model='pcie-root-port'><address type='pci' bus='0x00' slot='0x01' function='0x0'/></controller>
  <controller type='pci' index='2' model='pcie-root-port'><address type='pci' bus='0x00' slot='0x01' function='0x1'/></controller>
  <disk><target dev='vda' bus='virtio'/><address type='pci' bus='0x01' slot='0x00' function='0x0'/></disk>
</devices></domain>
XML
# THE ONE A COUNT GETS WRONG, which is the whole reason the function compares
# bus numbers instead of counting controllers. vdb sits on 0x08 -- the bridge's
# OWN bus, not a root port -- leaving root port 9 free. Three root ports and
# three occupied buses would read "full" and send the operator to add a port
# they already have.
cat >"$WORK/pci-bridgebus.xml" <<'XML'
<domain><devices>
  <controller type='pci' index='0' model='pcie-root'/>
  <controller type='pci' index='1' model='pcie-root-port'><address type='pci' bus='0x00' slot='0x02' function='0x0'/></controller>
  <controller type='pci' index='2' model='pcie-root-port'><address type='pci' bus='0x00' slot='0x02' function='0x1'/></controller>
  <controller type='pci' index='8' model='pcie-to-pci-bridge'><address type='pci' bus='0x01' slot='0x00' function='0x0'/></controller>
  <controller type='pci' index='9' model='pcie-root-port'><address type='pci' bus='0x00' slot='0x02' function='0x7'/></controller>
  <disk><target dev='vda' bus='virtio'/><address type='pci' bus='0x02' slot='0x00' function='0x0'/></disk>
  <disk><target dev='vdb' bus='virtio'/><address type='pci' bus='0x08' slot='0x00' function='0x0'/></disk>
</devices></domain>
XML
# i440fx, where a virtio disk goes on the legacy bus: claiming a full set here
# would name a fix that has nothing to do with the refusal.
cat >"$WORK/pci-noports.xml" <<'XML'
<domain><devices>
  <controller type='pci' index='0' model='pci-root'/>
  <disk><target dev='vda' bus='virtio'/><address type='pci' bus='0x00' slot='0x05' function='0x0'/></disk>
</devices></domain>
XML
# A virsh that exits 0 and prints nothing is not the same failure as a virsh
# that exits non-zero, and the two guards that catch them are separate lines.
: >"$WORK/pci-empty.xml"

s28_pci_xml=""
virsh_uri() { [ -n "$s28_pci_xml" ] && cat "$s28_pci_xml" || return 1; }
s28_ports() {
	local rc=0
	s28_pci_xml="$1"
	source_pcie_ports_full || rc=$?
	echo "$rc"
}

check "every root port taken is a full set" 0 "$(s28_ports "$WORK/pci-full.xml")"
check "one spare port is not" 1 "$(s28_ports "$WORK/pci-free.xml")"
check "a device on the bridge's own bus fills no root port" 1 \
	"$(s28_ports "$WORK/pci-bridgebus.xml")"
check "and a domain with no root ports is not a full set either" 1 \
	"$(s28_ports "$WORK/pci-noports.xml")"
check "a virsh that fails says so rather than guessing" 2 "$(s28_ports "")"
check "and so does one that exits 0 with an empty document" 2 \
	"$(s28_ports "$WORK/pci-empty.xml")"

s28_attach="$(extract "$BENCH" stage_ignore_disk | grep -v '^[[:space:]]*#')"
# THE DEFECT THAT MADE THE ROW USELESS: the hint existed and went nowhere the
# reader could find it afterwards.
check "the hint reaches the row, not only the operator's scrollback" 1 \
	"$(printf '%s' "$s28_attach" | grep -c 'could not attach the raw disk: \$attach_err\$attach_hint')"
check "the slot answer comes from the topology, not from libvirt's prose" 1 \
	"$(printf '%s' "$s28_attach" | grep -c 'if source_pcie_ports_full; then')"
check "and the machine-type hint is still there for its own case" 1 \
	"$(printf '%s' "$s28_attach" | grep -c '\*hotplug\*)')"

unset -f virsh_uri source_pcie_ports_full s28_ports
unset SOURCE_URI SOURCE_DOMAIN s28_pci_xml s28_attach


echo
echo "=== stage 28g: the aside is proved on a disk the bench planted ==="

# WHAT THIS SECTION IS FOR. 28g used to borrow a PRE-EXISTING qcow2 disk of the
# fixture to prove the aside claim, and on the first rig that actually had a
# second qcow2 disk it failed twice -- once because stage 20 leaves displaced
# sets of the fixture's own disks behind, so the exact aside count was already
# wrong before 28g made its own, and once because the excluded disk was still
# attached when 28f ran its flagless sync, which vmsync refuses for a disk whose
# replica is gone from under the ordinary name.
#
# Both are gone the moment the phase plants its own disk instead, and neither
# comes back by accident: the ordering and the teardown that make them
# impossible are pinned to the source text below, because a run on hardware
# cannot tell a phase that was reordered back from one that never moved.
s28g="$(extract "$BENCH" ignore_disk_aside_phase)"
stage28g="$(extract "$BENCH" stage_ignore_disk)"
restore28g="$(extract "$BENCH" ignore_disk_restore)"
s28g_code() { printf '%s' "$1" | grep -v '^[[:space:]]*#'; }
s28g_line() { s28g_code "$1" | grep -n -- "$2" | sed -n '1s/:.*//p'; }
s28g_before() {
	local a b
	a="$(s28g_line "$1" "$2")"
	b="$(s28g_line "$1" "$3")"
	if [ -n "$a" ] && [ -n "$b" ] && [ "$a" -lt "$b" ]; then printf 'yes'; else printf 'no'; fi
}

# --- the plant is the bench's own disk, at its own name ---------------------
check "the phase plants a qcow2 disk rather than naming one of the fixture's" 1 \
	"$(s28g_code "$s28g" | grep -c 'attach-disk .* --subdriver qcow2 --persistent')"
check "and nothing in it reads a second disk off the source" 0 \
	"$(s28g_code "$s28g" | grep -c 'source_qcow_devs | sed -n 2p')"
check "the file it creates is qcow2, because a raw one is never replicated" 1 \
	"$(s28g_code "$s28g" | grep -c "qemu-img create -f qcow2 '\$qfile' 8M")"
# target_aside_count globs on the base name, so a base that prefixed the other
# plant's would count that disk's displaced sets as this one's. Both names are
# READ from the source rather than restated here: two names written out in this
# file would agree with each other for ever and with bench.sh never.
s28g_raw="$(s28g_code "$stage28g" | sed -n 's|.*IGNORE_DISK_FILE="\$src_disk_dir/\([^"]*\)".*|\1|p')"
s28g_qcow="$(s28g_code "$s28g" | sed -n 's|.*qfile="\$src_disk_dir/\([^"]*\)".*|\1|p')"
check "both planted file names are found in the source" yes \
	"$([ -n "$s28g_raw" ] && [ -n "$s28g_qcow" ] && echo yes || echo no)"
check "the two planted files share no base-name prefix" no \
	"$(case "$s28g_raw" in "$s28g_qcow"*) echo yes ;; *) echo no ;; esac)"
check "nor the other way round" no \
	"$(case "$s28g_qcow" in "$s28g_raw"*) echo yes ;; *) echo no ;; esac)"

# --- the adopt is a reinit, and it is checked ------------------------------
#
# An incremental run stats every replicated disk on the target and refuses the
# whole run for one whose replica file is missing, which a disk attached after
# the pair was built always is. A plain sync here would be refused, so the
# phase would report a failure that is a fact about vmsync's contract rather
# than about the aside.
check "the disk is taken into the pair with a reinit" 1 \
	"$(s28g_code "$s28g" | grep -c 'bench_sync "\$sc" aside-adopt -reinit')"
check "and the reinit's own outcome is asserted, not assumed" 1 \
	"$(s28g_code "$s28g" | grep -c 'a reinit takes the newly attached disk into the pair')"
check "the replica file is proved to exist before anything displaces it" 1 \
	"$(s28g_code "$s28g" | grep -c 'the adopted disk has a replica file of its own')"
check "and that proof comes before the excluding run" yes \
	"$(s28g_before "$s28g" 'a replica file of its own' 'aside -ignore-disk=')"

# --- the count baseline ----------------------------------------------------
#
# The reinit renames every existing replica aside on its way through, so the
# "exactly one aside" assertion at the end would see those too.
check "the reinit's own displaced sets are swept" 1 \
	"$(s28g_code "$s28g" | grep -c '^	*sweep_replaced_disks$')"
check "the sweep runs after the reinit that makes them" yes \
	"$(s28g_before "$s28g" 'aside-adopt -reinit' 'sweep_replaced_disks')"
check "and before the exclusion whose aside it must not remove" yes \
	"$(s28g_before "$s28g" 'sweep_replaced_disks' 'aside -ignore-disk=')"

# --- the claims themselves, carried over whole -----------------------------
check "the orphan under the ordinary name is still asserted" 1 \
	"$(s28g_code "$s28g" | grep -c 'no longer sits under the ordinary disk name')"
check "the aside's existence is still asserted" 1 \
	"$(s28g_code "$s28g" | grep -c 'renamed aside rather than deleted')"
check "the run that makes it still has to report it" 1 \
	"$(s28g_code "$s28g" | grep -c 'reports it as a displaced set')"
check "a later run still has to attribute it" 1 \
	"$(s28g_code "$s28g" | grep -c 'still attributes the set to this replica')"
check "and the exact-count claim survives the move" 1 \
	"$(s28g_code "$s28g" | grep -c 'makes no second aside of the same disk')"
# The engine refuses a run whose -ignore-disk names a dev the source does not
# declare, so the attribution claim is unaskable once the disk is detached.
check "the attribution claim is asked before the disk goes back" yes \
	"$(s28g_before "$s28g" 'aside-again -ignore-disk=' 'ignore_disk_restore')"

# --- the teardown, which nothing else in the harness can do for it ----------
#
# Once the disk is detached the aside is unattributable for good: the engine
# matches a displaced set against the replica's own disk paths, and sweep_replaced_disks
# builds its glob from those same paths -- so after the exclusion has pointed
# that entry at the SOURCE's path, no sweep in this file can reach it either.
check "the phase removes its own aside on the target" 1 \
	"$(s28g_code "$s28g" | grep -c "rm -f '\${TARGET_DISK_PATH}/\${qbase}' \${TARGET_DISK_PATH}/\${qbase}.vmsync-replaced-\*")"
check "and the disk goes back through the one restore the stage shares" 1 \
	"$(s28g_code "$s28g" | grep -c '^	ignore_disk_restore$')"
# Both at the function's own indent, outside every `if [ "$ok" = 0 ]` block: a
# phase that stood down after planting still has a disk attached and a file on
# two hosts, and the next thing the stage does needs that root port back.
check "the teardown is not gated on the checks having passed" 1 \
	"$(s28g_code "$s28g" | grep -c '^	run_shell_on "\$TARGET_HOST" no "rm -f ')"

# --- where the phase sits in the stage -------------------------------------
check "the stage calls the phase" 1 \
	"$(s28g_code "$stage28g" | grep -c 'ignore_disk_aside_phase "\$sc" "\$src_disk_dir"')"
check "and calls it before it plants the raw disk" yes \
	"$(s28g_before "$stage28g" 'ignore_disk_aside_phase' 'qemu-img create -f raw')"
check "so the flagless sync that ends the stage comes after it" yes \
	"$(s28g_before "$stage28g" 'ignore_disk_aside_phase' 'bench_sync "\$sc" lifted')"
check "the trap is armed before the phase, so its plant is restored too" yes \
	"$(s28g_before "$stage28g" "trap 'ignore_disk_restore || true' RETURN EXIT" 'ignore_disk_aside_phase')"
# The phase's restore may stop and start the source. A --persistent attach to a
# SHUT-OFF domain succeeds and vmsync refuses an inactive source before it looks
# at any disk, so without this re-read 28a's refusal would be a refusal of the
# domain's state.
check "the source's state is re-read between the two plants" 1 \
	"$(s28g_code "$stage28g" | grep -c 'plant_state="\$(dom_state "\$SOURCE_URI" "\$SOURCE_DOMAIN"')"
check "and that re-read comes after the phase" yes \
	"$(s28g_before "$stage28g" 'ignore_disk_aside_phase' 'plant_state=')"
check "and before the raw plant it guards" yes \
	"$(s28g_before "$stage28g" 'plant_state=' 'qemu-img create -f raw')"
check "its stand-down keeps RETURN armed, so a stuck disk is still tried" 1 \
	"$(s28g_code "$stage28g" | grep -c 'SKIP source domain not running after the aside phase')"

# --- the restore asks about the dev, not about the format ------------------
#
# The one shared piece, and the reason a qcow2 plant was impossible before: the
# restore verified its detach with a reader that excludes qcow2 by construction,
# so a qcow2 disk read as detached the instant it was attached -- reporting a
# clean fixture, deleting the backing file of a disk the live domain still had
# open, and leaving every later stage's sync refused with nothing naming why.
check "the restore verifies the detach format-agnostically" 2 \
	"$(s28g_code "$restore28g" | grep -c 'source_dev_attached "\$IGNORE_DISK_PLANTED"')"
check "and asks the format-aware reader nowhere" 0 \
	"$(s28g_code "$restore28g" | grep -c 'source_nonqcow_devs')"
check "its stand-down row no longer calls the planted disk raw" 0 \
	"$(s28g_code "$restore28g" | grep -c 'planted raw disk')"

# --- the phase's own stand-downs -------------------------------------------
#
# Both target readers compose their path from TARGET_DISK_PATH. Empty, they glob
# at the filesystem root, where "no longer under the ordinary name" passes for a
# reason that has nothing to do with vmsync -- and stage 28 has no precondition
# on it, unlike stage 19.
check "it stands down without TARGET_DISK_PATH" 1 \
	"$(s28g_code "$s28g" | grep -c 'SKIP needs TARGET_DISK_PATH')"
check "and that stand-down comes before it creates anything" yes \
	"$(s28g_before "$s28g" 'SKIP needs TARGET_DISK_PATH' 'qemu-img create')"
check "it stands down rather than planting over an existing dev" 1 \
	"$(s28g_code "$s28g" | grep -c 'SKIP \$qdev is taken')"
check "and asks that question format-agnostically too" 1 \
	"$(s28g_code "$s28g" | grep -c 'if source_dev_attached "\$qdev"; then')"
# `return 0` throughout: every check in this phase is about the aside, and none
# of them is a precondition for the refusal the stage is named after. A phase
# that returned from the STAGE would take 28a..28f down with it.
check "no stand-down in the phase can end the stage" 0 \
	"$(s28g_code "$s28g" | grep -c 'return 1')"

unset -f s28g_code s28g_line s28g_before
unset s28g stage28g restore28g s28g_raw s28g_qcow


echo
echo "=== stage 29: syncing with no bridge helper on the target ==="

# THE CLAIM THIS STAGE EXISTS FOR: vmsync is usable on an estate that has not
# deployed vmsync-bridge-helper. The pre-commit integrity check is on by
# default and needs that binary, so the first thing such an estate meets is a
# refusal -- and the stage asserts both that the refusal names its own way past
# and that the way past actually works, twice, with both degradations
# announced.
#
# nobridge_sync is driven directly, because what it has to get right is which
# flags reach vmsync: BENCH_SYNC_EXTRA defaults to -compress, and -compress
# against a missing helper is refused by a DIFFERENT check that -no-checksum
# does not get past, so inheriting it would make every run in the stage fail
# for the wrong reason while the stage still reported a refusal.
#
# The stage body itself is pinned to its source text. Its four refusal claims
# are four separate greps of one line, and a run on hardware cannot tell a
# dropped claim from a refusal that stopped making it -- which is the whole
# reason the claims are asserted one by one rather than as a single match.
eval "$(extract "$BENCH" nobridge_sync)"

nb_args="$WORK/nb.args"
run_vmsync() {
	# The recorder. Everything after the scenario and phase is what vmsync
	# would be given.
	shift 2
	printf '%s\n' "$*" >"$nb_args"
}
nb_sent() {
	BENCH_SYNC_EXTRA=()
	[ -n "$1" ] && read -ra BENCH_SYNC_EXTRA <<<"$1"
	nobridge_sync scen phase -no-checksum
	cat "$nb_args"
}

check "a plain -compress is dropped" \
	"-no-checksum -target-disk-owner=off" \
	"$(nb_sent "-compress -target-disk-owner=off")"
check "and so is -compress=zstd with a level beside it" \
	"-no-checksum -target-disk-owner=off" \
	"$(nb_sent "-compress=zstd -compress-level=19 -target-disk-owner=off")"
check "and -netbuffer in both spellings" \
	"-no-checksum -target-disk-owner=off" \
	"$(nb_sent "-netbuffer -netbuffer=64k,256M -target-disk-owner=off")"
# -use-ssh without one of the other two is refused by vmsync in its own right,
# so carrying it into a helperless run buys a third unrelated refusal.
check "and -use-ssh, which has nothing left to tunnel" \
	"-no-checksum -target-disk-owner=off" \
	"$(nb_sent "-use-ssh -target-disk-owner=off")"
# THE OTHER HALF, and the one a careless filter breaks: everything that is not
# a bridge flag has to survive. -target-disk-owner=off is what makes a sync
# work at all under a session libvirt, so a stage that dropped it would fail
# for a reason that has nothing to do with the helper.
check "every other flag is kept, in order" \
	"-no-checksum -target-runtime-dir=/r -target-disk-owner=off -io-depth 8" \
	"$(nb_sent "-target-runtime-dir=/r -target-disk-owner=off -io-depth 8")"
check "an empty BENCH_SYNC_ARGS sends just the stage's own flags" \
	"-no-checksum" "$(nb_sent "")"
check "and a bridge-only one sends the same" \
	"-no-checksum" "$(nb_sent "-compress")"
unset -f run_vmsync

# --- the source text, so a deleted claim is a failure ----------------------
stage29="$(extract "$BENCH" stage_no_helper)"
s29_code() { printf '%s' "$stage29" | grep -v '^[[:space:]]*#'; }
s29_line() { s29_code | grep -n -- "$1" | sed -n '1s/:.*//p'; }

# THE ONE THAT MAKES THE STAGE MEAN ANYTHING. Pointed at the real helper path,
# every run below succeeds for the ordinary reason and all fourteen checks pass
# while testing nothing at all.
check "the stage points the helper path at something that cannot exist" 1 \
	"$(s29_code | grep -c 'local absent=/nonexistent/vmsync-bridge-helper')"
check "and uses it on the runs that must be helperless" 3 \
	"$(s29_code | grep -c -- '-bridge-helper-path "\$absent"')"
# 29d is the mirror and must NOT be helperless, or it compares nothing.
check "while the supervised comparison run does not" 1 \
	"$(s29_code | grep -c 'nobridge_sync "\$sc" supervised -no-checksum$')"

check "every sync in the stage goes through nobridge_sync" 4 \
	"$(s29_code | grep -c 'nobridge_sync "\$sc"')"
check "and none through bench_sync, which would add -compress" 0 \
	"$(s29_code | grep -c 'bench_sync "\$sc"')"

# The refusal has to be what ENDED the run. A plain grep of the whole log
# passes on a message that was printed and then recovered from.
check "the refusal is read from the line that ended the run" 1 \
	"$(s29_code | grep -c "grep -m1 'sync failed error=.\*vmsync-bridge-helper'")"
check "and each of its four claims is checked against that line" 4 \
	"$(s29_code | grep -c 'printf .%s. "\$ended" | grep_q')"

check "the full copy a reinit asks for is asserted" 1 \
	"$(s29_code | grep -c "grep_q 'starting full pull backup'")"
check "and the second run is asserted to be incremental" 1 \
	"$(s29_code | grep -c "grep_q 'starting incremental pull backup'")"
check "the unsupervised degradation is asserted to be announced" 1 \
	"$(s29_code | grep -c 'grep_q "UNSUPERVISED" "\$RUN_LOG"; then ok=0')"
check "and the unleased lock too" 1 \
	"$(s29_code | grep -c 'grep_q "run lock is NOT leased"')"
# The mirror reads the SAME grep and wants the opposite answer. Two one-sided
# pins could both pass against a vmsync that never prints the line; the pair
# cannot.
check "and the mirror wants that same warning ABSENT" 1 \
	"$(s29_code | grep -c 'grep_q "UNSUPERVISED" "\$RUN_LOG"; then ok=1')"
check "the helperless runs come before the supervised comparison" yes \
	"$([ "$(s29_line 'baseline -reinit -no-checksum')" -lt "$(s29_line 'supervised -no-checksum')" ] && echo yes || echo no)"

# --- and which transport every other stage actually uses --------------------
#
# THE SILENT REPLACEMENT. BENCH_SYNC_EXTRA is `${BENCH_SYNC_ARGS--compress}`,
# so setting BENCH_SYNC_ARGS at all drops the -compress default -- and a
# session-libvirt rig MUST set it, for -target-disk-owner=off alone. The flags
# appear in every logged command line, where an absence is not something a
# reader notices, so the harness said nothing and a rig copied uncompressed
# for weeks while its config comment said compression was "left out for a
# first run".
eval "$(extract "$BENCH" preflight_transport)"
TARGET_HOST=t29
CONF=/etc/bench.conf
pt_said() {
	# $1 is BENCH_SYNC_ARGS, or the word UNSET for a config that never sets it.
	BENCH_SYNC_EXTRA=()
	if [ "$1" = UNSET ]; then
		unset BENCH_SYNC_ARGS
	else
		BENCH_SYNC_ARGS="$1"
		[ -n "$1" ] && read -ra BENCH_SYNC_EXTRA <<<"$1"
	fi
	log() { printf '%s\n' "$*"; }
	preflight_transport
}

check "a bare -compress reads as bridged" bridged \
	"$(pt_said "-compress -target-disk-owner=off" | grep -oE 'bridged|UNCOMPRESSED|-compress default' | head -1)"
check "and so does -compress=zstd" bridged \
	"$(pt_said "-compress=zstd -compress-level=19" | grep -oE 'bridged|UNCOMPRESSED|-compress default' | head -1)"
check "and -netbuffer on its own" bridged \
	"$(pt_said "-netbuffer=64k,256M" | grep -oE 'bridged|UNCOMPRESSED|-compress default' | head -1)"
# -use-ssh creates no bridge -- it tunnels one that -compress/-netbuffer made,
# and vmsync refuses it on its own without them. Reporting it as bridged would
# promise a relay that cannot exist.
check "-use-ssh alone is not a bridge" UNCOMPRESSED \
	"$(pt_said "-use-ssh -target-disk-owner=off" | grep -oE 'bridged|UNCOMPRESSED|-compress default' | head -1)"
check "a config with no bridge flag says so plainly" UNCOMPRESSED \
	"$(pt_said "-target-runtime-dir=/r -target-disk-owner=off" | grep -oE 'bridged|UNCOMPRESSED|-compress default' | head -1)"
# NAMED, so the reader can see the line to edit rather than being told that
# one exists.
check "and quotes the setting that replaced the default" 1 \
	"$(pt_said "-target-disk-owner=off" | grep -c -- '"-target-disk-owner=off"')"
check "and says where it is" 1 \
	"$(pt_said "-target-disk-owner=off" | grep -c '/etc/bench.conf')"
# Unset and empty are different: unset takes the default, empty is a choice.
check "an unset BENCH_SYNC_ARGS takes the default" "-compress default" \
	"$(pt_said UNSET | grep -oE 'bridged|UNCOMPRESSED|-compress default' | head -1)"
check "while an empty one is a deliberate no" UNCOMPRESSED \
	"$(pt_said "" | grep -oE 'bridged|UNCOMPRESSED|-compress default' | head -1)"
unset -f log pt_said preflight_transport
unset TARGET_HOST CONF BENCH_SYNC_ARGS

# And said on a DRY RUN too, which is when somebody is checking what the real
# run would do. Everything else in preflight needs a host to ask; this needs
# only the config, so it goes in front of the skip.
pf_body="$(extract "$BENCH" preflight | grep -v '^[[:space:]]*#')"
pf_at() { printf '%s' "$pf_body" | grep -n -- "$1" | sed -n '1s/:.*//p'; }
check "the transport line is printed before the dry-run skip" yes \
	"$([ "$(pf_at preflight_transport)" -lt "$(pf_at 'DRY_RUN')" ] && echo yes || echo no)"
unset -f pf_at

echo
echo "=== stage 31: the source relay, and the wait it has to outlive ==="

# WHICH URI. vmsync runs a relay on the source only when it reaches that host
# over ssh, and a harness on the source host reaches it without one
# (qemu:///system). A stage that took that URI would have nothing to keep
# alive, so the answer for it has to be nothing, and the stage stands down.
eval "$(extract "$BENCH" relay_source_uri)"
s31_uri() {
	SOURCE_URI="$1"
	if [ "$2" = UNSET ]; then unset SOURCE_SSH_URI; else SOURCE_SSH_URI="$2"; fi
	relay_source_uri
}
check "a local source URI and no SOURCE_SSH_URI is no ssh URI" "" \
	"$(s31_uri qemu:///system UNSET)"
check "SOURCE_SSH_URI is taken when it is set" "qemu+ssh://root@src/system" \
	"$(s31_uri qemu:///system qemu+ssh://root@src/system)"
check "a SOURCE_URI that is an ssh one already is taken as it is" "qemu+ssh://root@src/system" \
	"$(s31_uri qemu+ssh://root@src/system UNSET)"
check "SOURCE_SSH_URI comes before an ssh SOURCE_URI" "qemu+ssh://u@other/session" \
	"$(s31_uri qemu+ssh://root@src/system qemu+ssh://u@other/session)"
check "a SOURCE_SSH_URI that is not an ssh one is no ssh URI" "" \
	"$(s31_uri qemu:///system qemu:///session)"
unset -f s31_uri
unset SOURCE_SSH_URI

# THE COMMAND LINE, through the real nobridge_sync and the real
# vmsync_common_args: the run under the fault has to be pointed at the ssh URI,
# carry its own transport and none of the conf's, and leave the usual source
# URI in place for everything after it.
eval "$(extract "$BENCH" relay_gap_sync)"
eval "$(extract "$BENCH" nobridge_sync)"
run_vmsync() {
	shift 2
	vmsync_common_args ""
	printf '%s\n' "${VMSYNC_ARGS[*]} $*"
}
SOURCE_URI=qemu:///system
TARGET_URI=qemu+ssh://root@tgt/system
SOURCE_DOMAIN=s31
TARGET_DOMAIN=s31
RELAY_SOURCE_URI=qemu+ssh://root@src/system
BENCH_SYNC_EXTRA=(-compress=zstd -netbuffer=64k,256M -use-ssh -target-disk-owner=off)
s31_cmd="$(relay_gap_sync relay-keepalive direct)"
check "the run under the fault reaches the source over ssh" 1 \
	"$(printf '%s\n' "$s31_cmd" | grep -c -- '-source-uri qemu+ssh://root@src/system ')"
check "and not by the usual URI as well" 0 \
	"$(printf '%s\n' "$s31_cmd" | grep -c -- 'qemu:///system')"
check "it is bridged, verified and under the fault" 1 \
	"$(printf '%s\n' "$s31_cmd" | grep -c -- ' -compress -verify=fast -test=relay-gap ')"
check "the conf's own bridge flags are dropped, -use-ssh among them" 0 \
	"$(printf '%s\n' "$s31_cmd" | grep -cE -- '-compress=zstd|-netbuffer|-use-ssh')"
check "and its other flags are kept" 1 \
	"$(printf '%s\n' "$s31_cmd" | grep -c -- ' -target-disk-owner=off$')"
check "-use-ssh is there when the stage asks for it" 1 \
	"$(relay_gap_sync relay-keepalive use-ssh -use-ssh | grep -c -- ' -test=relay-gap -use-ssh ')"
relay_gap_sync relay-keepalive direct >/dev/null
check "the usual source URI is back once the run is over" qemu:///system "$SOURCE_URI"
unset -f run_vmsync relay_gap_sync nobridge_sync
unset s31_cmd RELAY_SOURCE_URI BENCH_SYNC_EXTRA TARGET_URI

# WHAT ONE RUN HAS TO SHOW. Four checks, driven with logs written here. The
# answers are the ok value each check was given, in order: 0 is a pass, and
# SKIP is a check recorded as not attempted.
eval "$(extract "$BENCH" relay_gap_checks)"
bench_sync_ok() { [ "${RUN_RC:-0}" = 0 ]; }
log_reason() { :; }
fo_check() { printf '%s ' "$3"; }
ungraded_row() { printf '%s ' "$3"; }
# The labels as well, for the one case below that asks which checks a skipped
# run was recorded under.
s31_labels() {
	fo_check() { printf '[%s] ' "$2"; }
	ungraded_row() { printf '[%s] ' "$2"; }
	s31
	fo_check() { printf '%s ' "$3"; }
	ungraded_row() { printf '%s ' "$3"; }
}
source_qcow_devs() { [ -z "$s31_devs" ] || printf '%s\n' $s31_devs; }
# s31_log LEASE WAITED DEV... -- a run's log. An empty LEASE leaves the
# fault's line out.
s31_log() {
	local lease="$1" waited="$2" d
	shift 2
	{
		echo "INFO starting incremental pull backup vm=s31"
		[ -z "$lease" ] || echo "WARNING TEST FAULT relay-gap: waiting between the commit and -verify for longer than the idle lease the source relay was started with. Only the keepalive keeps that relay there for the verify relay_idle_lease_seconds=$lease waiting_seconds=$waited keepalive_every_seconds=45"
		for d in "$@"; do echo "INFO verify: images match disk=$d"; done
	} >"$WORK/s31.log"
}
s31() {
	RUN_LOG="$WORK/s31.log"
	relay_gap_checks relay-keepalive "with -use-ssh" | sed 's/ $//'
}

RUN_RC=0
RUN_WALL_SECONDS=176.412
s31_devs="vda vdb"
s31_log 120 170 vda vdb
check "a two-disk run that waited, verified both and missed no keepalive passes all four" "0 0 0 0" "$(s31)"

RUN_RC=1
check "a run that failed fails the first" "1 0 0 0" "$(s31)"
RUN_RC=0

s31_log 120 100 vda vdb
check "a wait shorter than the lease proves nothing" "0 1 0 0" "$(s31)"
s31_log 120 120 vda vdb
check "nor does one exactly as long" "0 1 0 0" "$(s31)"
# A run with no fault line never waited, so it had no relay to ask: its last
# check is recorded as not attempted rather than passed.
s31_log "" "" vda vdb
check "nor does a run with no fault line at all" "0 1 0 SKIP" "$(s31)"
s31_log "" ""
RUN_RC=1
check "a run refused before its wait fails three and passes none" "1 1 1 SKIP" "$(s31)"
RUN_RC=0
s31_log 120 170 vda vdb
RUN_WALL_SECONDS=4.208
check "nor a run that says it waited and was over before it could have" "0 1 0 0" "$(s31)"
RUN_WALL_SECONDS=176.412

s31_log 120 170 vda
check "one disk verified out of two is not every disk" "0 0 1 0" "$(s31)"
# A device name that begins like another must not answer for it.
s31_devs="vda vdab"
s31_log 120 170 vdab
check "vdab verified does not make vda verified" "0 0 1 0" "$(s31)"
s31_devs=""
s31_log 120 170 vda vdb
check "no disk listed means none was asked for, which is not a pass" "0 0 1 0" "$(s31)"
s31_devs="vda vdb"

s31_log 120 170 vda vdb
echo "WARNING the relay on the source host did not answer its keepalive. error=timeout" >>"$WORK/s31.log"
check "a keepalive that went unanswered is reported, whatever the run did" "0 0 0 1" "$(s31)"

# A RIG THAT CANNOT DO -use-ssh. vmsync refuses the run before it copies
# anything, and says so in the line that ends it. That is the rig's answer and
# not vmsync's, so nothing is failed and nothing is passed.
s31_refused='ERROR sync failed error=nbd bridge requires SSH port forwarding (direct-tcpip channels) to be permitted on src, but a test connection failed: ssh: rejected: administratively prohibited'
s31_log "" ""
echo "$s31_refused" >>"$WORK/s31.log"
RUN_RC=1
check "a run refused for want of ssh port forwarding skips all four" "SKIP SKIP SKIP SKIP" "$(s31)"
check "and records them under the names the checks have" \
	"[with -use-ssh the sync and its verify succeed] [with -use-ssh the run waited longer than the relay's idle lease] [with -use-ssh every disk is verified after the wait] [with -use-ssh the relay answered every keepalive]" \
	"$(s31_labels)"
s31_log 120 170 vda vdb
check "and under the names a run that passes is graded by" \
	"[with -use-ssh the sync and its verify succeed] [with -use-ssh the run waited longer than the relay's idle lease] [with -use-ssh every disk is verified after the wait] [with -use-ssh the relay answered every keepalive]" \
	"$(RUN_RC=0; s31_labels)"
# Only when that refusal is what ended the run: the words alone, in the log of
# a run that went on, excuse nothing.
s31_log 120 170 vda
echo "$s31_refused" >>"$WORK/s31.log"
RUN_RC=0
check "the same words in a run that succeeded excuse nothing" "0 0 1 0" "$(s31)"
unset s31_refused
unset -f relay_gap_checks bench_sync_ok log_reason source_qcow_devs s31_log s31 s31_labels
unset s31_devs RUN_RC RUN_WALL_SECONDS RUN_LOG
# fo_check and ungraded_row were replaced above; the real ones come back for
# whatever follows.
eval "$(extract "$BENCH" fo_check)"
eval "$(extract "$BENCH" ungraded_row)"

# THE STAND-DOWNS, driven through the real stage. Each thing the rig has to
# provide is taken away in turn: the stage has to stop before its first sync
# and say which one was missing, because a run that cannot connect fails every
# check for a reason the keepalive has no part in.
#
# s31_stage URI LIBVIRT SSH_RC [RUN_RC [SAID]] -- URI is SOURCE_SSH_URI or
# UNSET; LIBVIRT says whether libvirt reaches the source by it; SSH_RC is what
# the ssh to the source host exits with (255: no connection, 1: no helper
# there, 0: fine); RUN_RC and SAID are how the runs under the fault end and
# the line they end on. Prints one line per sync the stage made, then its
# precondition rows.
eval "$(extract "$BENCH" stage_relay_keepalive)"
# The transport section above dropped its own log(); the stage calls one.
log() { :; }
s31_stage() {
	local uri="$1" libvirt="$2" ssh_rc="$3" run_rc="${4:-0}" said="${5:-}"
	fresh_csv
	SOURCE_URI=qemu:///system
	if [ "$uri" = UNSET ]; then unset SOURCE_SSH_URI; else SOURCE_SSH_URI="$uri"; fi
	domain_exists() {
		VIRSH_ERR="error: failed to connect to the hypervisor"
		[ "$1" = "qemu+ssh://root@src/system" ] && [ "$libvirt" = yes ]
	}
	ssh_host_cmd() { return "$ssh_rc"; }
	stage_needs_target_shutoff() { return 0; }
	RUN_LOG="$WORK/s31-stage.log"
	relay_gap_sync() {
		echo "sync $2"
		RUN_RC="$run_rc"
		printf '%s\n' "$said" >"$RUN_LOG"
	}
	relay_gap_checks() { :; }
	bench_sync() {
		echo "sync $2"
		RUN_RC=0
		echo "INFO starting incremental pull backup" >"$RUN_LOG"
	}
	bench_sync_ok() { [ "$RUN_RC" = 0 ]; }
	bench_sync_hint() { :; }
	log_reason() { :; }
	stage_relay_keepalive
	awk -F, 'NR>1 && $2 == "precondition" { print $9 }' "$CSV"
}
SOURCE_HOST=src
SOURCE_DOMAIN=s31
CONF=/etc/bench.conf
check "with everything in place the stage makes its three syncs and stands down for nothing" \
	"sync direct sync use-ssh sync usual-source" \
	"$(s31_stage qemu+ssh://root@src/system yes 0 | tr '\n' ' ' | sed 's/ $//')"
check "no ssh URI for the source: stood down, nothing synced" \
	"SKIP no ssh URI for the source (SOURCE_SSH_URI)" \
	"$(s31_stage UNSET yes 0)"
check "libvirt cannot reach the source by the ssh URI: stood down, nothing synced" \
	"SKIP libvirt cannot reach the source over ssh" \
	"$(s31_stage qemu+ssh://root@src/system no 0)"
check "ssh to the source host does not connect: stood down, nothing synced" \
	"SKIP ssh to the source host does not work" \
	"$(s31_stage qemu+ssh://root@src/system yes 255)"
check "ssh connects and the helper is not there: stood down, nothing synced" \
	"SKIP no bridge helper on source" \
	"$(s31_stage qemu+ssh://root@src/system yes 1)"
SOURCE_HOST=""
check "no SOURCE_HOST to ask: stood down, nothing synced" \
	"SKIP SOURCE_HOST unset" \
	"$(s31_stage qemu+ssh://root@src/system yes 0)"
SOURCE_HOST=src

# VMSYNC'S OWN LOGIN, which nothing above can answer for. The ssh command tries
# the account's other keys when the one it was given is refused; vmsync offers
# SSH_KEY and no other. So every check above passes on a host that refuses
# vmsync, and the first run is the first to know. It ends the stage there.
s31_login='ERROR sync failed error=connect ssh for source qemu-img execution: ssh dial 192.0.2.1:22: ssh: handshake failed: ssh: unable to authenticate, attempted methods [none publickey], no supported methods remain'
check "vmsync cannot log in to the source: stood down after the one run that found out" \
	"sync direct SKIP vmsync cannot log in to the source host over ssh" \
	"$(s31_stage qemu+ssh://root@src/system yes 0 1 "$s31_login" | tr '\n' ' ' | sed 's/ $//')"
# Only that failure, and only when it is what ended the run.
check "a first run that failed for another reason is graded, and the stage goes on" \
	"sync direct sync use-ssh sync usual-source" \
	"$(s31_stage qemu+ssh://root@src/system yes 0 1 'ERROR sync failed error=verify: disk vda could not be compared' | tr '\n' ' ' | sed 's/ $//')"
check "the same words in a run that succeeded stop nothing" \
	"sync direct sync use-ssh sync usual-source" \
	"$(s31_stage qemu+ssh://root@src/system yes 0 0 "$s31_login" | tr '\n' ' ' | sed 's/ $//')"
unset s31_login
unset -f s31_stage stage_relay_keepalive domain_exists ssh_host_cmd stage_needs_target_shutoff relay_gap_sync relay_gap_checks bench_sync bench_sync_ok bench_sync_hint log_reason
unset SOURCE_HOST SOURCE_DOMAIN SOURCE_URI SOURCE_SSH_URI CONF RUN_RC RUN_LOG

# AND THE STAGE ITSELF: both roads to the relay, each followed by its checks,
# and nothing synced before the stage knows it has an ssh URI.
s31_code() { extract "$BENCH" stage_relay_keepalive | grep -v '^[[:space:]]*#'; }
s31_line() { s31_code | grep -n -- "$1" | sed -n '1s/:.*//p'; }
check "one run under the fault goes without -use-ssh" 1 \
	"$(s31_code | grep -c 'relay_gap_sync "\$sc" direct$')"
check "and one goes with it" 1 \
	"$(s31_code | grep -c 'relay_gap_sync "\$sc" use-ssh -use-ssh$')"
check "each run is followed by its checks" yes \
	"$([ "$(s31_line 'relay_gap_sync "\$sc" direct')" -lt "$(s31_line 'relay_gap_checks "\$sc" "without -use-ssh"')" ] \
		&& [ "$(s31_line 'relay_gap_checks "\$sc" "without -use-ssh"')" -lt "$(s31_line 'relay_gap_sync "\$sc" use-ssh')" ] \
		&& [ "$(s31_line 'relay_gap_sync "\$sc" use-ssh')" -lt "$(s31_line 'relay_gap_checks "\$sc" "with -use-ssh"')" ] && echo yes || echo no)"
check "the stage stands down for want of an ssh URI before its first sync" yes \
	"$([ "$(s31_line 'SKIP no ssh URI for the source')" -lt "$(s31_line 'relay_gap_sync')" ] && echo yes || echo no)"
check "and for want of a helper on the source" yes \
	"$([ "$(s31_line 'SKIP no bridge helper on source')" -lt "$(s31_line 'relay_gap_sync')" ] && echo yes || echo no)"
check "it ends on an ordinary sync from the usual source URI" yes \
	"$([ "$(s31_line 'relay_gap_checks "\$sc" "with -use-ssh"')" -lt "$(s31_line 'bench_sync "\$sc" usual-source')" ] && echo yes || echo no)"
unset -f s31_code s31_line

echo
echo "=== stage 4: what -ignore-external-snapshot sees (4f, 4g) ==="

# THE SNAPSHOT ITSELF. libvirt snapshots every disk it is not told to skip, so
# the one helper every phase goes through has to name every disk: the tampered
# one as external, the rest as snapshot=no.
eval "$(extract "$BENCH" ext_snapshot_take)"
log() { :; }
warn() { :; }
SOURCE_URI=qemu:///system
SOURCE_DOMAIN=s4
TAMPER_DISK_DEV=vdb
s4_take() {
	# $1: what domblklist answers; $2: virsh's exit status; then the helper's args
	local devs="$1" rc="$2"
	shift 2
	fresh_csv
	domain_disk_devs() { [ -z "$devs" ] || printf '%s\n' $devs; }
	virsh_uri() {
		shift
		echo "virsh $*"
		return "$rc"
	}
	ext_snapshot_take "$@"
	echo "rc=$?"
	awk -F, 'NR>1 { print $2 ":" $9 }' "$CSV"
}
check "the tampered disk is snapshotted and every other disk is told to stay" \
	"virsh snapshot-create-as --domain s4 --name n1 --diskspec vdb,snapshot=external --diskspec vda,snapshot=no --diskspec vdc,snapshot=no --disk-only --atomic rc=0" \
	"$(s4_take "vda vdb vdc" 0 n1 | tr '\n' ' ' | sed 's/ $//')"
check "extra arguments reach snapshot-create-as, which is how --no-metadata is asked for" \
	"virsh snapshot-create-as --domain s4 --name n2 --diskspec vdb,snapshot=external --disk-only --atomic --no-metadata rc=0" \
	"$(s4_take "vdb" 0 n2 --no-metadata | tr '\n' ' ' | sed 's/ $//')"
check "a domain whose disks cannot be listed is not snapshotted at all" \
	"rc=1 precondition:FAIL disk enumeration failed; snapshot not attempted" \
	"$(s4_take "" 0 n3 | tr '\n' ' ' | sed 's/ $//')"
check "a snapshot libvirt refuses stops the caller" "rc=1" "$(s4_take "vdb" 1 n4 | grep '^rc=')"
unset -f s4_take domain_disk_devs

# THE MERGE. It is the one step that can leave the SOURCE damaged, so every
# way it can go wrong ends the harness, and the overlay file is deleted only
# when it is one this stage named and nothing runs on it any more.
eval "$(extract "$BENCH" ext_snapshot_merge)"
EXTSNAP_PREFIX="vmsync-bench-extsnap-"
SOURCE_HOST=src
SOURCE_LOCAL=yes
s4_merge() {
	# $1: blockcommit's exit status; $2: the file the disk is on afterwards; $3: the overlay
	local rc="$1" now="$2"
	: >"$WORK/s4-ran"
	(
		virsh_uri() { return "$rc"; }
		disk_source_path() { printf '%s' "$now"; }
		run_shell_on() { echo "ran: $3" >>"$WORK/s4-ran"; }
		die() {
			echo "DIED"
			exit 1
		}
		warn() { :; }
		ext_snapshot_merge "$3"
		echo "merged"
	)
	cat "$WORK/s4-ran"
}
check "a merge that worked deletes the overlay it merged" \
	"merged ran: rm -f '/d/s4.vmsync-bench-extsnap-9'" \
	"$(s4_merge 0 /d/s4.qcow2 /d/s4.vmsync-bench-extsnap-9 | tr '\n' ' ' | sed 's/ $//')"
check "a blockcommit that failed stops the harness" "DIED" "$(s4_merge 1 /d/s4.qcow2 /d/s4.vmsync-bench-extsnap-9)"
check "a disk still on a bench overlay after the merge stops the harness" "DIED" \
	"$(s4_merge 0 /d/s4.vmsync-bench-extsnap-9 /d/s4.vmsync-bench-extsnap-9)"
check "a disk whose file cannot be read after the merge stops the harness" "DIED" \
	"$(s4_merge 0 "" /d/s4.vmsync-bench-extsnap-9)"
check "a file this stage did not name is never deleted" "merged" "$(s4_merge 0 /d/s4.qcow2 /d/somebody-elses.qcow2)"
unset -f s4_merge ext_snapshot_merge

# THE PHASE, driven run by run. Each of its four syncs is played from three
# words: the exit status, what the log says (skip, incr, full or none) and
# whether the replica's checkpoint moved (move or stay). The defaults are what
# a build that looks at the disk does. A build that counts libvirt's records
# differs in exactly two runs, and every other variation is a run that only
# half did what the check asks for.
#
# s4_phase prints each check's label and the ok it was given.
eval "$(extract "$BENCH" ext_snapshot_flag_phase)"
eval "$(extract "$COMMON" prom_sum)"
TARGET_URI=qemu+ssh://root@tgt/system
TARGET_DOMAIN=s4
s4_phase() {
	local cp=10 taken="" merged=0
	RUN_LOG="$WORK/s4.log"
	RUN_PROM="$WORK/s4.prom"
	ext_snapshot_take() {
		taken="$1"
		merged=0
	}
	ext_snapshot_merge() { merged=1; }
	# On the overlay until it is merged.
	disk_source_path() { if [ "$merged" = 0 ]; then printf '/d/s4.%s' "$taken"; else printf '/d/s4.qcow2'; fi; }
	# libvirt lists the snapshot taken with a record, never the --no-metadata one.
	virsh_uri() {
		case "$*" in
		*snapshot-list*) case "$taken" in *-record) printf '%s\n' "$taken" ;; esac ;;
		esac
		return 0
	}
	vmsync_meta_field() { [ "${S4_META:-readable}" = unreadable ] || printf 'cp-%d' "$cp"; }
	log_reason() { :; }
	played() {
		RUN_RC="$1"
		case "$2" in
		skip) echo "INFO the source domain runs on an external snapshot taken since the last sync and -ignore-external-snapshot is set, skipping sync" >"$RUN_LOG" ;;
		incr) echo "INFO starting incremental pull backup" >"$RUN_LOG" ;;
		full) echo "INFO starting full pull backup (no incremental bitmap)" >"$RUN_LOG" ;;
		none) : >"$RUN_LOG" ;;
		esac
		[ "$3" = stay ] || cp=$((cp + 1))
	}
	bench_sync() {
		printf 'ran %s: %s\n' "$2" "${*:3}"
		rm -f "$RUN_PROM"
		case "$2" in
		unrecorded-flag) played ${S4_UNRECORDED_FLAG:-0 skip stay} ;;
		unrecorded-sync)
			played ${S4_UNRECORDED_SYNC:-0 incr move}
			[ "${S4_WARNED:-yes}" = yes ] && echo "WARNING this sync runs on top of an external snapshot taken since the last sync." >>"$RUN_LOG"
			printf 'vmsync_external_snapshot_count{vm="s4"} %s\n' "${S4_METRIC:-1}" >"$RUN_PROM"
			;;
		unrecorded-merged) played ${S4_MERGED:-0 incr move} ;;
		leftover-record-flag) played ${S4_LEFTOVER_FLAG:-0 incr move} ;;
		esac
	}
	fo_check() { printf '%s=%s\n' "$2" "$3"; }
	ext_snapshot_flag_phase
	echo "phase rc=$?"
}
# s4_said LABEL -- the ok one check was given.
s4_said() { s4_phase | sed -n "s/^$1=//p"; }

check "a build that looks at the disk passes all seven checks" "0 0 0 0 0 0 0" \
	"$(s4_phase | grep -v '^phase rc=' | sed -n 's/^.*=\([01]\)$/\1/p' | tr '\n' ' ' | sed 's/ $//')"
check "and the phase ends cleanly" "phase rc=0" "$(s4_phase | tail -1)"
# WHICH runs carry the flag is the test. The two that ask what the flag sees
# have it; the one that has to copy on top of the snapshot must not, or it
# would be skipped and its metric and warning never looked at.
check "the two runs that ask what the flag sees are given it, and the one that must copy is not" \
	"ran unrecorded-flag: -ignore-external-snapshot|ran unrecorded-sync: -verify=fast|ran unrecorded-merged: -verify=fast|ran leftover-record-flag: -ignore-external-snapshot -verify=fast" \
	"$(s4_phase | grep '^ran ' | tr '\n' '|' | sed 's/|$//')"

s4_skip="-ignore-external-snapshot skips a run on a snapshot that has no record"
check "4f: a flagged run that synced on top of the unrecorded snapshot fails" 1 "$(S4_UNRECORDED_FLAG="0 incr move" s4_said "$s4_skip")"
check "4f: one that says it skipped and moved the replica's checkpoint fails" 1 "$(S4_UNRECORDED_FLAG="0 skip move" s4_said "$s4_skip")"
check "4f: one that moved nothing and never said it skipped fails" 1 "$(S4_UNRECORDED_FLAG="0 none stay" s4_said "$s4_skip")"
check "4f: one that says it skipped and exited non-zero fails" 1 "$(S4_UNRECORDED_FLAG="1 skip stay" s4_said "$s4_skip")"
check "4f: a checkpoint that cannot be read proves nothing stayed put" 1 "$(S4_META=unreadable s4_said "$s4_skip")"

s4_metric="without the flag the sync runs on top of it and the metric counts the disk"
check "4f: a metric that counts no disk on the snapshot fails" 1 "$(S4_METRIC=0 s4_said "$s4_metric")"
check "4f: a sync on top of it that failed fails, whatever the metric says" 1 "$(S4_UNRECORDED_SYNC="1 incr move" s4_said "$s4_metric")"
check "4f: a sync on top of a snapshot that says nothing fails" 1 \
	"$(S4_WARNED=no s4_said "and it warns that the snapshot is being copied on top of")"

s4_merged="once it is merged back the chain goes on incrementally"
check "4f: a full copy after the merge fails" 1 "$(S4_MERGED="0 full move" s4_said "$s4_merged")"
check "4f: a failed sync after the merge fails" 1 "$(S4_MERGED="1 incr move" s4_said "$s4_merged")"

s4_noskip="-ignore-external-snapshot does not skip for a record with no snapshot behind it"
check "4g: a flagged run that skipped for the leftover record fails" 1 "$(S4_LEFTOVER_FLAG="0 skip stay" s4_said "$s4_noskip")"
check "4g: one that copied in full fails" 1 "$(S4_LEFTOVER_FLAG="0 full move" s4_said "$s4_noskip")"
check "4g: one that says incremental and left the replica's checkpoint where it was fails" 1 "$(S4_LEFTOVER_FLAG="0 incr stay" s4_said "$s4_noskip")"
check "4g: one that exited non-zero fails" 1 "$(S4_LEFTOVER_FLAG="1 incr move" s4_said "$s4_noskip")"
unset s4_skip s4_metric s4_merged s4_noskip

# The fixture checks are checks of the FIXTURE: without them the two runs
# above could be passing on a snapshot libvirt lists, or on no leftover at all.
check "the unrecorded snapshot is checked to be on an overlay libvirt does not list" 1 \
	"$(extract "$BENCH" ext_snapshot_flag_phase | grep -c 'fo_check "\$sc" "the source runs on an overlay libvirt has no record of"')"
check "and the leftover record is checked to be listed still" 1 \
	"$(extract "$BENCH" ext_snapshot_flag_phase | grep -c 'fo_check "\$sc" "the source is flat again and libvirt still lists the merged snapshot"')"
# 4f asks for no record and 4g for one: the only difference in how they are taken.
check "4f takes its snapshot with --no-metadata" 1 \
	"$(extract "$BENCH" ext_snapshot_flag_phase | grep -c 'ext_snapshot_take "\$name" --no-metadata || return 1$')"
check "4g takes its snapshot with a record" 1 \
	"$(extract "$BENCH" ext_snapshot_flag_phase | grep -c 'ext_snapshot_take "\$name" || return 1$')"
check "the stage runs the phase, and not on a dry run" 1 \
	"$(extract "$BENCH" stage_external_snapshot | grep -A1 'if \[ "\$DRY_RUN" != yes \]; then$' | grep -c 'ext_snapshot_flag_phase || return 1')"
unset -f s4_phase s4_said ext_snapshot_flag_phase ext_snapshot_take ext_snapshot_merge disk_source_path virsh_uri vmsync_meta_field log_reason played bench_sync prom_sum
unset SOURCE_URI SOURCE_DOMAIN TAMPER_DISK_DEV EXTSNAP_PREFIX SOURCE_HOST SOURCE_LOCAL TARGET_URI TARGET_DOMAIN RUN_LOG RUN_PROM RUN_RC
# fo_check was replaced above; the real one comes back for whatever follows.
eval "$(extract "$BENCH" fo_check)"

echo
echo "=== stage 32: a guest is frozen for the start of its backup, and no longer ==="
eval "$(extract "$BENCH" frozen_start_watch)"
eval "$(extract "$BENCH" frozen_start_thawed_before)"
eval "$(extract "$BENCH" frozen_start_kept_ms)"
eval "$(extract "$BENCH" frozen_start_seconds_frozen)"
eval "$(extract "$BENCH" frozen_start_left_clean)"
eval "$(extract "$BENCH" frozen_start_admin_uri)"
eval "$(extract "$BENCH" frozen_start_close_connection)"
eval "$(extract "$BENCH" frozen_start_guest_state)"
eval "$(extract "$BENCH" stage_frozen_start)"
log() { :; }
warn() { :; }

# WHAT THE STAGE READS OUT OF A LOG, on logs written here.
s32_nofreeze='2026/12/24 09:59:58 WARNING Filesystem freeze failed: this checkpoint is CRASH-CONSISTENT only error=agent not configured'
s32_fault='2026/12/24 09:59:58 WARNING TEST FAULT stalled-log: the guest is frozen'
s32_thaw='2026/12/24 10:00:01 INFO the source filesystems were frozen and are thawed again freeze_to_thaw_ms=3004 trigger=the backup job has started'
s32_mark='2026/12/24 10:00:01 INFO stopping libvirt backup job trigger=cleanup'
s32_log="$WORK/s32-lines.log"
# s32_before LINE... -- what frozen_start_thawed_before answers for a log of those lines
s32_before() {
	printf '%s\n' "$@" >"$s32_log"
	local rc=0
	frozen_start_thawed_before "$s32_log" 'stopping libvirt backup job' || rc=$?
	echo "$rc"
}
check "a guest said to be thawed before the marker is one" 0 "$(s32_before "$s32_thaw" "$s32_mark")"
check "one said to be thawed after it is not" 1 "$(s32_before "$s32_mark" "$s32_thaw")"
check "nor is a guest that was never thawed" 1 "$(s32_before "$s32_mark")"
check "nor a thaw with no marker to come before" 1 "$(s32_before "$s32_thaw")"
check "a guest that could not be frozen is told apart from both" 2 "$(s32_before "$s32_nofreeze" "$s32_mark")"
check "a log that is not there reads as never frozen" 2 \
	"$(rc=0; frozen_start_thawed_before "$WORK/s32-absent.log" x || rc=$?; echo "$rc")"
printf '%s\n' "$s32_fault" "$s32_thaw" "${s32_thaw/3004/9}" >"$s32_log"
check "how long the guest was kept is read from the first line that says it is thawed" 3004 "$(frozen_start_kept_ms "$s32_log")"
printf '%s\n' "$s32_fault" "$s32_mark" >"$s32_log"
check "and is nothing when the run never says it" "" "$(frozen_start_kept_ms "$s32_log")"
check "or left no log" "" "$(frozen_start_kept_ms "$WORK/s32-absent.log")"
printf '%s\n' "$s32_fault" "$s32_thaw" >"$s32_log"
check "the time frozen is read between two lines, across a minute" 3 \
	"$(frozen_start_seconds_frozen "$s32_log" 'TEST FAULT stalled-log' 'source filesystems were frozen and are thawed again')"
check "and is nothing when the second line is missing" "" \
	"$(frozen_start_seconds_frozen "$s32_log" 'TEST FAULT stalled-log' 'no such line')"
check "or the first" "" \
	"$(frozen_start_seconds_frozen "$s32_log" 'no such line' 'source filesystems were frozen and are thawed again')"
unset -f s32_before
unset s32_nofreeze s32_fault s32_thaw s32_mark s32_log

# HOW THE STAGE CLOSES A RUN'S CONNECTION, against a libvirt daemon that is
# played. What is played is set by variables:
#   S32_DAEMON  virtqemud | libvirtd | none   the daemon that answers virt-admin
#   S32_MODE    system | session              and the instance it serves
#   S32_CLOSES  yes | no                      whether it closes a connection
#                                             when told to
# Its clients are the lines of $s32_clients, "ID PID" each, a PID of - for a
# client that came over the network and has none, and of ! for one the daemon
# will not tell of. What it was told to close is appended to $s32_closed.
s32_clients="$WORK/s32-clients"
s32_closed="$WORK/s32-closed"
virt-admin() {
	local uri="$2" verb="$3" server="$4" want="${5:-}" id pid
	[ "$1" = -c ] || return 2
	[ "$uri" = "${S32_DAEMON:-virtqemud}:///${S32_MODE:-system}" ] && [ "$server" = "${S32_DAEMON:-virtqemud}" ] || return 1
	case "$verb" in
	client-list)
		printf ' Id   Transport   Connected since\n--------------------------------------------------\n'
		while read -r id pid; do
			printf ' %-4s unix        2026-12-27 10:00:00+0100\n' "$id"
		done <"$s32_clients"
		;;
	client-info)
		while read -r id pid; do
			[ "$id" = "$want" ] || continue
			[ "$pid" != '!' ] || return 1
			printf 'id             : %s\nconnection_time: 2026-12-27 10:00:00+0100\ntransport      : unix\nreadonly       : no\n' "$id"
			[ "$pid" = - ] || printf 'unix_user_id   : 0\nunix_user_name : root\nunix_process_id: %s\n' "$pid"
		done <"$s32_clients"
		;;
	client-disconnect)
		[ "${S32_CLOSES:-yes}" = yes ] || return 1
		printf '%s %s %s\n' "$uri" "$server" "$want" >>"$s32_closed"
		;;
	esac
}
# s32_process ARG -- start a process with ARG on its command line, which stays
# until it is killed, and print its process id once the command line shows.
s32_process() {
	bash -c 'kill -STOP $$' vmsync -source-domain s32 "$1" >/dev/null 2>&1 &
	local pid=$! i=0
	until tr '\0' ' ' 2>/dev/null <"/proc/$pid/cmdline" | grep -q -- " $1 "; do
		sleep 0.02
		i=$((i + 1))
		[ "$i" -lt 250 ] || break
	done
	echo "$pid"
}
s32_end() {
	kill -KILL "$@" 2>/dev/null
	wait "$@" 2>/dev/null
}

SOURCE_URI=qemu:///system
: >"$s32_clients"
check "the daemon behind a local system URI, of separate daemons" "virtqemud:///system" "$(frozen_start_admin_uri)"
check "of one daemon" "libvirtd:///system" "$(S32_DAEMON=libvirtd frozen_start_admin_uri)"
check "the daemon behind a local session URI" "virtqemud:///session" "$(SOURCE_URI=qemu:///session S32_MODE=session frozen_start_admin_uri)"
check "a session URI does not find the system daemon" "" "$(SOURCE_URI=qemu:///session frozen_start_admin_uri)"
check "no daemon that virt-admin reaches: none" "" "$(S32_DAEMON=none frozen_start_admin_uri)"
check "a source on another machine: none" "" "$(SOURCE_URI=qemu+ssh://root@elsewhere/system frozen_start_admin_uri)"

# The run to close is the process started with the fault. Beside it: another
# vmsync, a process whose argument only begins like the fault, a client with no
# process id, one whose process has gone, and one the daemon will not tell of.
s32_run="$(s32_process -test=slow-backup-start)"
s32_other="$(s32_process -test=slow-freeze)"
s32_near="$(s32_process -test=slow-backup-starts)"
printf '%s\n' "11 $s32_other" "12 $s32_run" "13 -" "14 $s32_near" "15 2999999999" "16 !" >"$s32_clients"
s32_log="$WORK/s32-close.log"
s32_out="$WORK/s32-close.out"
s32_says='2026/12/27 10:00:00 WARNING TEST FAULT slow-backup-start: libvirt has started the backup job'
# s32_ended PID -- wait for the watcher PID, and end it when it is still there
# after five seconds: one that waits for a line that never comes waits for ten
# minutes.
s32_ended() {
	local n=0
	while kill -0 "$1" 2>/dev/null && [ "$n" -lt 50 ]; do
		sleep 0.1
		n=$((n + 1))
	done
	kill "$1" 2>/dev/null
	wait "$1" 2>/dev/null
}
# s32_watcher -- the watcher, under the shell options bench.sh runs with: a
# command that fails there ends it, and it would close nothing.
s32_watcher() {
	(
		set -euo pipefail
		frozen_start_close_connection "$s32_log" "${S32_DAEMON:-virtqemud}:///system" "$s32_out"
	) &
}
# s32_close -- what closing does for a run that says its guest is frozen
s32_close() {
	rm -f "$s32_out"
	: >"$s32_closed"
	echo "$s32_says" >"$s32_log"
	s32_watcher
	s32_ended $!
	printf '%s|%s' "$(cat "$s32_out" 2>/dev/null)" "$(tr '\n' ';' <"$s32_closed")"
}
check "the run's connection is closed, and no other client's" \
	"closed=1|virtqemud:///system virtqemud 12;" "$(s32_close)"
check "the server asked is the daemon's own name" \
	"closed=1|libvirtd:///system libvirtd 12;" "$(S32_DAEMON=libvirtd s32_close)"
check "a daemon that will not close it: none closed, and said so" "closed=0|" "$(S32_CLOSES=no s32_close)"
printf '%s\n' "11 $s32_other" "13 -" "14 $s32_near" >"$s32_clients"
check "a run that is not among the clients: none closed" "closed=0|" "$(s32_close)"
printf '%s\n' "11 $s32_other" "12 $s32_run" >"$s32_clients"
# It waits for the run to say that its guest is frozen, and acts on that line once.
rm -f "$s32_out"
: >"$s32_closed"
: >"$s32_log"
s32_watcher
s32_watch=$!
sleep 0.5
check "nothing is closed before the run says its guest is frozen" "|" \
	"$(cat "$s32_out" 2>/dev/null)|$(cat "$s32_closed")"
echo "$s32_says" >>"$s32_log"
s32_ended "$s32_watch"
check "and it is once the run does, once" "closed=1|virtqemud:///system virtqemud 12" \
	"$(cat "$s32_out" 2>/dev/null)|$(cat "$s32_closed")"
check "the watcher gives up on a run that never says so" 1 \
	"$(extract "$BENCH" frozen_start_close_connection | grep -c 'while \[ \$i -lt 6000 \]; do$')"
s32_end "$s32_run" "$s32_other" "$s32_near"
unset -f s32_close s32_watcher s32_ended
unset s32_run s32_other s32_near s32_log s32_out s32_watch s32_says

# WHAT THE GUEST'S AGENT SAYS, with virsh played.
s32_asked="$WORK/s32-asked"
virsh_uri() {
	printf '%s\n' "$*" >"$s32_asked"
	[ -n "$S32_ANSWER" ] || return 1
	printf '%s\n' "$S32_ANSWER"
}
SOURCE_DOMAIN=s32
check "an agent that says thawed" thawed "$(S32_ANSWER='{"return":"thawed"}' frozen_start_guest_state)"
check "one that says frozen" frozen "$(S32_ANSWER='{"return":"frozen"}' frozen_start_guest_state)"
check "one that does not answer says nothing" "" "$(S32_ANSWER="" frozen_start_guest_state)"
check "an answer that is no state says nothing" "" "$(S32_ANSWER='error: Guest agent is not responding' frozen_start_guest_state)"
check "it is the source guest's agent that is asked, for its freeze status" \
	'qemu:///system qemu-agent-command s32 {"execute":"guest-fsfreeze-status"}' "$(cat "$s32_asked")"
check "an agent that does not answer does not end the stage, under the bench's own shell options" "went on:" \
	"$(set -euo pipefail; S32_ANSWER=""; state="$(frozen_start_guest_state)"; echo "went on:$state")"
unset -f virsh_uri
unset s32_asked

# AND THE SHAPE OF THE PHASE THAT USES THEM, read before the stage is run: a
# watcher the stage does not end holds up every run below for ten minutes.
s32_code() { extract "$BENCH" stage_frozen_start | grep -v '^[[:space:]]*#'; }
check "the watcher that closes a connection reads the log of the run it is for" 1 \
	"$(s32_code | grep -c 'frozen_start_close_connection "\$RUN_DIR/logs/\$sc.closed-connection.log" "\$admin" "\$out" &$')"
check "it is started before that run and ended after it, and the guest's agent is asked after both" \
	'frozen_start_close_connection|bench_sync "$sc" closed-connection|kill "$watch"|wait "$watch"|frozen_start_guest_state' \
	"$(s32_code | sed -n '/frozen_start_close_connection /,$p' | grep -o -e 'frozen_start_close_connection' -e 'bench_sync "\$sc" closed-connection' -e 'kill "\$watch"' -e 'wait "\$watch"' -e 'frozen_start_guest_state' | tr '\n' '|' | sed 's/|$//')"

# THE STAGE, with vmsync played. The source's backup job and checkpoints are
# kept in two files, because the stage watches them from a background process
# while the played sync changes them.
#
# What is played is set by variables, each defaulting to what a correct vmsync
# does on a guest that can be frozen:
#   S32_AGENT        yes | no         can the guest be frozen
#   S32_GIVEN        "RC JOB CP THAW" the run held still: its exit, the job the
#                    source shows meanwhile (mine | other | none), whether it
#                    made a checkpoint (new | none), and when it thawed
#                    (before | after the line saying it stands still | never)
#   S32_REFUSED      "RC THAW LEFT"   the start reported refused: LEFT is what
#                    stays on the source (nothing | job | checkpoint)
#   S32_SLOW         "RC MS SAID LEFT"  the start that does not return: how
#                    long the run says it kept the guest, in milliseconds, and
#                    whether it says it gave up (gaveup | silent)
#   S32_FREEZE       "RC MS SAID STARTED LEFT"  the freeze slower than the
#                    limit: how long the run says it kept the guest, whether
#                    it says it gave up, and whether a backup job was started
#                    all the same (yes | no)
#   S32_LATE         "RC SECONDS SAID LEFT"  the freeze whose answer is kept
#                    back: how long after the freeze the queued thaw ran, and
#                    whether one was left at all (queued | none)
#   S32_STALL        "RC SECONDS"     the log that takes nothing: the run's
#                    exit, and how long after the freeze the guest was thawed
#                    by the clock of the log's lines (a number | never)
#   S32_STALL_KNOWN  yes | no         does this vmsync know that last fault
#   S32_CLOSED       "RC HOW STATE LEFT"  the run whose connection is closed
#                    with its guest frozen. HOW is what it does about the thaw
#                    that fails: new (asks again on a new connection, and says
#                    so) | quiet (the same, without saying so) | both (says
#                    so, and that the guest is still frozen) | frozen (gives
#                    up) | late (it had thawed before the connection closed).
#                    STATE is what the guest's agent says after the run
#                    (thawed | frozen | none, when it does not answer)
#   S32_CLIENT       listed | missing     is that run among the daemon's clients
#   S32_DAEMON, S32_CLOSES                the daemon, as played above
#   S32_AFTER        incr | full | fail   the sync after a failed start
#   S32_KNOWN        yes | no         does this vmsync know the faults
#   S32_SAYS         yes | no         do its runs say that the fault took
#   S32_TARGET       off | running    the state the stage finds the target in
s32_stage() {
	fresh_csv
	RUN_DIR="$WORK/s32"
	rm -rf "$RUN_DIR"
	mkdir -p "$RUN_DIR/logs"
	local jobf="$RUN_DIR/job" cpsf="$RUN_DIR/cps" guestf="$RUN_DIR/guest" n=1
	: >"$jobf"
	echo "vmsync-cpt-1" >"$cpsf"
	echo thawed >"$guestf"
	: >"$s32_clients"
	: >"$s32_closed"
	dom_state() { echo "${S32_STATE:-running}"; }
	stage_needs_target_shutoff() { [ "${S32_TARGET:-off}" = off ]; }
	# virsh, played: the guest's agent answers from $guestf, a thaw the stage
	# asks for is noted, and anything else is the stage asking whether a
	# backup job is running already.
	virsh_uri() {
		case "$2" in
		qemu-agent-command) [ "$(cat "$guestf")" = none ] || printf '{"return":"%s"}\n' "$(cat "$guestf")" ;;
		domfsthaw)
			echo thawed >"$guestf"
			: >"$RUN_DIR/given-back"
			;;
		*) [ "${S32_BUSY:-no}" = yes ] ;;
		esac
	}
	source_job_export() { cat "$jobf"; }
	source_own_checkpoints() { cat "$cpsf"; }
	bench_sync_ok() { [ "$RUN_RC" = 0 ]; }
	bench_sync_hint() { :; }
	log_reason() { :; }
	fo_check() { printf '%s=%s\n' "$2" "$3"; }
	# A row that is not graded, and beside it why, for the checks that ask.
	ungraded_row() {
		printf '%s=%s\n' "$2" "$3"
		printf '%s\t%s\n' "$2" "${4:-}" >>"$RUN_DIR/reasons"
	}
	# said LINE -- one line of the played run's log, stamped a second after the last
	local clock=0
	said() {
		printf '2026/12/24 10:00:%02d %s\n' "$clock" "$1" >>"$RUN_LOG"
	}
	# A freeze that took says nothing: the guest is frozen while it would.
	freeze() { [ "${S32_AGENT:-yes}" = yes ] || said "WARNING Filesystem freeze failed: this checkpoint is CRASH-CONSISTENT only error=agent not configured"; }
	# thaw TRIGGER [MS] -- the one line a run writes once its guest is thawed
	thaw() { [ "${S32_AGENT:-yes}" = no ] || said "INFO the source filesystems were frozen and are thawed again freeze_to_thaw_ms=${2:-180} trigger=$1"; }
	fault() { [ "${S32_SAYS:-yes}" = no ] || said "WARNING TEST FAULT $1"; }
	bench_sync() {
		local phase="$2" rc job cp when left secs ms spoke begun how state runpid waited
		printf 'ran %s: %s\n' "$phase" "${*:3}"
		RUN_LOG="$RUN_DIR/logs/$1.$phase.log"
		: >"$RUN_LOG"
		clock=0
		RUN_RC=0
		case "$phase" in
		baseline)
			RUN_RC="${S32_BASELINE:-0}"
			said "INFO starting incremental pull backup"
			;;
		given-back)
			if [ "${S32_KNOWN:-yes}" = no ]; then
				said 'ERROR invalid -test error=unknown -test fault "stall-after-backup-start"'
				RUN_RC=2
				return 0
			fi
			read -r rc job cp when <<<"${S32_GIVEN:-0 mine new before}"
			freeze
			if [ "$cp" = new ]; then
				n=$((n + 1))
				echo "vmsync-cpt-$n" >>"$cpsf"
			fi
			case "$job" in
			mine) echo "vmsync-$(uname -n)-vmsync-cpt-$n-vda" >"$jobf" ;;
			other) echo "vmsync-$(uname -n)-vmsync-cpt-0-vda" >"$jobf" ;;
			esac
			[ "$when" != before ] || thaw "the backup job has started"
			fault "stall-after-backup-start: the backup job has started and the guest is thawed."
			[ "$when" != after ] || thaw "cleanup"
			# Long enough for the stage's watcher, which looks twice a second.
			sleep 1.2
			: >"$jobf"
			RUN_RC="$rc"
			;;
		refused)
			read -r rc when left <<<"${S32_REFUSED:-1 before nothing}"
			freeze
			fault "fail-backup-start: libvirt has started the backup job and made its checkpoint"
			[ "$when" != before ] || thaw "starting the backup job failed"
			said "INFO stopping libvirt backup job trigger=cleanup"
			[ "$when" != after ] || thaw "cleanup"
			[ "$left" != job ] || echo "vmsync-$(uname -n)-vmsync-cpt-9-vda" >"$jobf"
			[ "$left" != checkpoint ] || echo "vmsync-cpt-9" >>"$cpsf"
			RUN_RC="$rc"
			;;
		slow)
			read -r rc ms spoke left <<<"${S32_SLOW:-1 3000 gaveup nothing}"
			freeze
			if [ "${S32_AGENT:-yes}" = no ]; then
				said "ERROR sync failed error=-test=slow-backup-start needs a guest that could be frozen: the limit it outwaits protects a frozen guest"
				RUN_RC=1
				return 0
			fi
			thaw "the backup job did not start in time" "$ms"
			[ "$spoke" != gaveup ] || said "ERROR sync failed error=the backup job had not started 3s after the freeze was asked for (-freeze-timeout)"
			[ "$left" != job ] || echo "vmsync-$(uname -n)-vmsync-cpt-9-vda" >"$jobf"
			[ "$left" != checkpoint ] || echo "vmsync-cpt-9" >>"$cpsf"
			RUN_RC="$rc"
			;;
		slow-freeze)
			read -r rc ms spoke begun left <<<"${S32_FREEZE:-1 2100 gaveup no nothing}"
			# The freeze takes after the run has given up on it, and is undone.
			freeze
			thaw "the guest's freeze did not take in time" "$ms"
			[ "$begun" != yes ] || said "INFO source nbd port in use side=source kind=nbd_export"
			[ "$spoke" != gaveup ] || said "ERROR sync failed error=the guest's filesystems were still not frozen 1s after the freeze was asked for (-freeze-timeout)"
			[ "$left" != job ] || echo "vmsync-$(uname -n)-vmsync-cpt-9-vda" >"$jobf"
			[ "$left" != checkpoint ] || echo "vmsync-cpt-9" >>"$cpsf"
			RUN_RC="$rc"
			;;
		late-answer)
			read -r rc secs spoke left <<<"${S32_LATE:-1 3 queued nothing}"
			if [ "${S32_AGENT:-yes}" = no ]; then
				# The fault does nothing there: an ordinary sync.
				freeze
				said "INFO starting incremental pull backup"
				return 0
			fi
			fault "late-freeze-answer: the guest is frozen, and nobody is told"
			clock="$secs"
			[ "$spoke" != queued ] || said "INFO the thaw queued behind the guest's freeze has run, so the guest is not frozen"
			said "ERROR sync failed error=the guest's filesystems were still not frozen 1s after the freeze was asked for (-freeze-timeout)"
			[ "$left" != job ] || echo "vmsync-$(uname -n)-vmsync-cpt-9-vda" >"$jobf"
			[ "$left" != checkpoint ] || echo "vmsync-cpt-9" >>"$cpsf"
			RUN_RC="$rc"
			;;
		stalled-log)
			if [ "${S32_STALL_KNOWN:-yes}" = no ]; then
				said 'ERROR invalid -test error=unknown -test fault "stalled-log"'
				RUN_RC=2
				return 0
			fi
			read -r rc secs <<<"${S32_STALL:-0 0}"
			freeze
			# A sync that completes, with the fault or without: it makes a
			# checkpoint, which is on the source for whatever runs next.
			n=$((n + 1))
			echo "vmsync-cpt-$n" >>"$cpsf"
			if [ "${S32_AGENT:-yes}" = no ]; then
				# The fault does nothing there: an ordinary sync.
				said "INFO starting incremental pull backup"
				return 0
			fi
			fault "stalled-log: the guest is frozen, and from now on nothing this run writes to its log gets through"
			if [ "$secs" != never ]; then
				clock="$secs"
				thaw "the backup job has started"
			fi
			RUN_RC="$rc"
			;;
		closed-connection)
			read -r rc how state left <<<"${S32_CLOSED:-1 new thawed nothing}"
			freeze
			if [ "${S32_AGENT:-yes}" = no ]; then
				said "ERROR sync failed error=-test=slow-backup-start needs a guest that could be frozen: the limit it outwaits protects a frozen guest"
				RUN_RC=1
				return 0
			fi
			# The run is a process started with the fault and a client of the
			# daemon, which is how the stage finds the connection to close.
			runpid="$(s32_process -test=slow-backup-start)"
			[ "${S32_CLIENT:-listed}" != listed ] || echo "7 $runpid" >"$s32_clients"
			fault "slow-backup-start: libvirt has started the backup job and made its checkpoint"
			# The start does not return, and the stage closes the connection meanwhile.
			waited=0
			until [ -s "$RUN_DIR/frozen-start.closed" ] || [ "$waited" -ge 20 ]; do
				sleep 0.1
				waited=$((waited + 1))
			done
			s32_end "$runpid"
			case "$how" in
			new | quiet | both)
				said "WARNING filesystem thaw failed on this run's connection to the source; asking again on a new connection error=internal error: client socket is closed"
				[ "$how" = quiet ] || said "WARNING thawed the source filesystems on a new connection to the source, after the thaw had failed on this run's own attempt=1"
				thaw "the backup job did not start in time" 3000
				[ "$how" != both ] || said "ERROR sync failed error=the backup job had not started 3s after the freeze was asked for (-freeze-timeout) -- and the source guest's filesystems are still FROZEN"
				[ "$how" = both ] || said "ERROR sync failed error=the backup job had not started 3s after the freeze was asked for (-freeze-timeout), so the guest's thaw was asked for and nothing was copied"
				;;
			frozen)
				said "WARNING filesystem thaw attempt failed attempt=3 of=3 error=internal error: client socket is closed"
				said "ERROR FILESYSTEM THAW FAILED: this guest's filesystems are still FROZEN and it will block on every write"
				said "ERROR sync failed error=the backup job had not started 3s after the freeze was asked for (-freeze-timeout) -- and the source guest's filesystems are still FROZEN"
				;;
			late)
				thaw "the backup job did not start in time" 3000
				said "ERROR sync failed error=the backup job had not started 3s after the freeze was asked for (-freeze-timeout), so the guest's thaw was asked for and nothing was copied"
				;;
			esac
			echo "$state" >"$guestf"
			[ "$left" != job ] || echo "vmsync-$(uname -n)-vmsync-cpt-9-vda" >"$jobf"
			[ "$left" != checkpoint ] || echo "vmsync-cpt-9" >>"$cpsf"
			RUN_RC="$rc"
			;;
		after-*)
			: >"$jobf"
			sed -i '/^vmsync-cpt-9$/d' "$cpsf"
			case "${S32_AFTER:-incr}" in
			incr) said "INFO starting incremental pull backup" ;;
			full) said "INFO starting full pull backup (no incremental bitmap)" ;;
			fail)
				said "INFO starting incremental pull backup"
				RUN_RC=1
				;;
			esac
			;;
		esac
	}
	stage_frozen_start
	awk -F, 'NR>1 && ($2 == "precondition" || $2 == "dryrun") { print $2 "=" $9 }' "$CSV"
}
# s32_said LABEL -- what one check of the stage was given: 0, 1, or N/A.
s32_said() { s32_stage | sed -n "s/^$1=//p"; }
TAMPER_DISK_DEV=vda
SOURCE_URI=qemu:///system
SOURCE_DOMAIN=s32
CONF=/etc/bench.conf

s32_all="$(s32_stage)"
check "a correct vmsync on a guest that freezes passes every check" \
	"0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0" \
	"$(printf '%s\n' "$s32_all" | grep -v '^ran ' | sed 's/^.*=//' | tr '\n' ' ' | sed 's/ $//')"
check "with one run under each fault, each failed start followed by an ordinary sync" \
	"ran baseline: |ran given-back: -test=stall-after-backup-start -verify=fast|ran refused: -test=fail-backup-start|ran after-refused: -verify=fast|ran slow: -test=slow-backup-start|ran after-slow: -verify=fast|ran slow-freeze: -test=slow-freeze -freeze-timeout 1|ran after-slow-freeze: -verify=fast|ran late-answer: -test=late-freeze-answer -freeze-timeout 1|ran after-late-answer: -verify=fast|ran stalled-log: -test=stalled-log -verify=fast|ran closed-connection: -test=slow-backup-start|ran after-closed-connection: -verify=fast" \
	"$(printf '%s\n' "$s32_all" | grep '^ran ' | tr '\n' '|' | sed 's/|$//')"
unset s32_all
check "a guest with no agent: the thaws and the limit do not apply, the rest passes" \
	"0 0 N/A 0 N/A 0 0 N/A 0 0 0 0 N/A 0 0 N/A N/A N/A 0 0" \
	"$(S32_AGENT=no s32_stage | grep -v '^ran ' | sed 's/^.*=//' | tr '\n' ' ' | sed 's/ $//')"

s32_job="when the guest is given back its backup job is running, for a checkpoint this run made"
check "32a: no backup job on the source while the run stands still fails" 1 "$(S32_GIVEN="0 none new before" s32_said "$s32_job")"
check "32a: a job for another checkpoint than this run's fails" 1 "$(S32_GIVEN="0 other new before" s32_said "$s32_job")"
check "32a: a job, and no checkpoint made by this run, fails" 1 "$(S32_GIVEN="0 mine none before" s32_said "$s32_job")"
check "32a: a guest thawed only after the run stood still fails" 1 "$(S32_GIVEN="0 mine new after" s32_said "and the guest is thawed by then")"
check "32a: a guest never thawed fails" 1 "$(S32_GIVEN="0 mine new never" s32_said "and the guest is thawed by then")"
check "32a: a run under the stall that failed fails" 1 "$(S32_GIVEN="1 mine new before" s32_said "a run held still right after its backup start completes and verifies")"
check "32a: a run that never said it stood still fails" 1 "$(S32_SAYS=no s32_said "a run held still right after its backup start completes and verifies")"
check "32a: a vmsync that does not know the fault fails once and the stage stops" \
	"ran baseline: |ran given-back: -test=stall-after-backup-start -verify=fast|a run can be held still right after its backup start=1" \
	"$(S32_KNOWN=no s32_stage | tr '\n' '|' | sed 's/|$//')"

check "32b: a start reported refused that ends in success fails" 1 "$(S32_REFUSED="0 before nothing" s32_said "refused: a start reported as refused fails the run")"
check "32b: a failure that never said the fault took fails" 1 "$(S32_SAYS=no s32_said "refused: a start reported as refused fails the run")"
s32_thaw="refused: the guest is thawed before anything is cleaned up"
check "32b: a guest thawed after the cleanup began fails" 1 "$(S32_REFUSED="1 after nothing" s32_said "$s32_thaw")"
check "32b: a guest never thawed fails" 1 "$(S32_REFUSED="1 never nothing" s32_said "$s32_thaw")"
s32_clean="refused: no backup job and no checkpoint of that run are left on the source"
check "32b: a backup job left on the source fails" 1 "$(S32_REFUSED="1 before job" s32_said "$s32_clean")"
check "32b: a checkpoint left on the source fails" 1 "$(S32_REFUSED="1 before checkpoint" s32_said "$s32_clean")"
s32_next="refused: the next sync is incremental and verifies"
check "32b: a next sync that copies in full fails" 1 "$(S32_AFTER=full s32_said "$s32_next")"
check "32b: a next sync that fails fails" 1 "$(S32_AFTER=fail s32_said "$s32_next")"

s32_gave="slow: a start that does not return is given up on"
check "32c: a slow start that ends in success fails" 1 "$(S32_SLOW="0 3000 gaveup nothing" s32_said "$s32_gave")"
check "32c: a run that failed without saying it gave up fails" 1 "$(S32_SLOW="1 3000 silent nothing" s32_said "$s32_gave")"
s32_limit="slow: the guest is thawed within three seconds of its freeze being asked for"
check "32c: a guest kept for four seconds still passes" 0 "$(S32_SLOW="1 4000 gaveup nothing" s32_said "$s32_limit")"
check "32c: one kept a millisecond longer fails" 1 "$(S32_SLOW="1 4001 gaveup nothing" s32_said "$s32_limit")"
check "32c: a run that does not say how long it kept the guest fails" 1 "$(S32_SLOW="1 x gaveup nothing" s32_said "$s32_limit")"
check "32c: a job left on the source fails" 1 "$(S32_SLOW="1 3000 gaveup job" s32_said "slow: no backup job and no checkpoint of that run are left on the source")"
check "32c: a checkpoint left on the source fails" 1 "$(S32_SLOW="1 3000 gaveup checkpoint" s32_said "slow: no backup job and no checkpoint of that run are left on the source")"
check "32c: a next sync that copies in full fails" 1 "$(S32_AFTER=full s32_said "slow: the next sync is incremental and verifies")"

s32_ends="slow-freeze: a freeze that has not taken by -freeze-timeout ends the run"
check "32d: a slow freeze that ends in success fails" 1 "$(S32_FREEZE="0 2100 gaveup no nothing" s32_said "$s32_ends")"
check "32d: a failure that does not say the freeze did not take in time fails" 1 "$(S32_FREEZE="1 2100 silent no nothing" s32_said "$s32_ends")"
check "32d: a backup job started all the same fails" 1 "$(S32_FREEZE="1 2100 gaveup yes nothing" s32_said "slow-freeze: no backup job is started for a guest whose freeze is still out")"
s32_late="slow-freeze: the guest is thawed as soon as its late freeze answers"
check "32d: a guest thawed a second after its late freeze still passes" 0 "$(S32_FREEZE="1 3000 gaveup no nothing" s32_said "$s32_late")"
check "32d: one kept a millisecond longer fails" 1 "$(S32_FREEZE="1 3001 gaveup no nothing" s32_said "$s32_late")"
check "32d: a run that does not say how long it kept the guest fails" 1 "$(S32_FREEZE="1 x gaveup no nothing" s32_said "$s32_late")"
check "32d: a job left on the source fails" 1 "$(S32_FREEZE="1 2100 gaveup no job" s32_said "slow-freeze: no backup job and no checkpoint of that run are left on the source")"
check "32d: a checkpoint left on the source fails" 1 "$(S32_FREEZE="1 2100 gaveup no checkpoint" s32_said "slow-freeze: no backup job and no checkpoint of that run are left on the source")"
check "32d: a next sync that copies in full fails" 1 "$(S32_AFTER=full s32_said "slow-freeze: the next sync is incremental and verifies")"

s32_left="late-answer: a thaw is left with libvirt for a freeze that has not answered"
check "32e: a run that leaves no thaw behind fails" 1 "$(S32_LATE="1 3 none nothing" s32_said "$s32_left")"
check "32e: a run that ends in success fails" 1 "$(S32_LATE="0 3 queued nothing" s32_said "$s32_left")"
s32_back="late-answer: that thaw gives the guest back within four seconds of its freeze"
check "32e: four seconds by the log's clock still pass" 0 "$(S32_LATE="1 4 queued nothing" s32_said "$s32_back")"
check "32e: five fail" 1 "$(S32_LATE="1 5 queued nothing" s32_said "$s32_back")"
check "32e: a thaw that never ran fails the time too" 1 "$(S32_LATE="1 3 none nothing" s32_said "$s32_back")"
check "32e: a job left on the source fails" 1 "$(S32_LATE="1 3 queued job" s32_said "late-answer: no backup job and no checkpoint of that run are left on the source")"
check "32e: a checkpoint left on the source fails" 1 "$(S32_LATE="1 3 queued checkpoint" s32_said "late-answer: no backup job and no checkpoint of that run are left on the source")"
check "32e: a guest with no agent is not graded, and no sync is made to check what it left" \
	"ran late-answer: -test=late-freeze-answer -freeze-timeout 1|ran stalled-log: -test=stalled-log -verify=fast" \
	"$(S32_AGENT=no s32_stage | grep '^ran ' | sed -n '/^ran late-answer/,/^ran stalled-log/p' | tr '\n' '|' | sed 's/|$//')"
printf '%s\n' '2026/12/24 10:00:01 WARNING TEST FAULT late-freeze-answer: frozen' '2026/12/24 10:00:04 INFO the thaw queued behind the guest'"'"'s freeze has run' >"$WORK/s32-late.log"
check "the time frozen can be read between two other lines" 3 \
	"$(frozen_start_seconds_frozen "$WORK/s32-late.log" 'TEST FAULT late-freeze-answer' "thaw queued behind the guest's freeze has run")"

s32_done="stalled-log: a run whose log takes nothing while its guest is frozen completes and verifies"
check "32f: a run that failed fails" 1 "$(S32_STALL="1 0" s32_said "$s32_done")"
check "32f: a run that never said the fault took fails" 1 "$(S32_SAYS=no s32_said "$s32_done")"
s32_quick="stalled-log: the guest is thawed within a second, while its log takes nothing"
check "32f: a guest thawed a second later by the log's clock still passes" 0 "$(S32_STALL="0 1" s32_said "$s32_quick")"
check "32f: one thawed two seconds later fails" 1 "$(S32_STALL="0 2" s32_said "$s32_quick")"
check "32f: one thawed when the log took lines again, six seconds later, fails" 1 "$(S32_STALL="0 6" s32_said "$s32_quick")"
check "32f: a guest never said to be thawed fails" 1 "$(S32_STALL="0 never" s32_said "$s32_quick")"
check "32f: a vmsync that does not know the fault fails, and is asked nothing more" \
	"stalled-log: a run can have its log stalled while its guest is frozen=1" \
	"$(S32_STALL_KNOWN=no s32_stage | grep '^stalled-log: ')"
check "32f: a guest with no agent is not graded" \
	"stalled-log: the guest is thawed within a second, while its log takes nothing=N/A" \
	"$(S32_AGENT=no s32_stage | grep '^stalled-log: ')"

s32_given="closed-connection: a guest whose run lost its connection to the source is not left frozen"
s32_told="closed-connection: the run says it thawed the guest on a new connection"
# s32_closing -- what the stage's two checks of that run were given, whether the
# stage thawed the guest itself, and what the daemon was told to close.
s32_closing() {
	local rows
	rows="$(s32_stage | grep -e "^$s32_given=" -e "^$s32_told=" | sed 's/^.*=//' | tr '\n' ' ' | sed 's/ $//')"
	printf '%s|%s|%s' "$rows" "$([ -e "$WORK/s32/given-back" ] && echo thawed-by-the-stage)" "$(tr '\n' ';' <"$s32_closed")"
}
check "32g: the run's connection is the one closed, the guest is thawed and the run says how" \
	"0 0||virtqemud:///system virtqemud 7;" "$(s32_closing)"
check "32g: on a libvirt of one daemon too" \
	"0 0||libvirtd:///system libvirtd 7;" "$(S32_DAEMON=libvirtd s32_closing)"
check "32g: a guest left frozen fails both checks, and the stage thaws it" \
	"1 1|thawed-by-the-stage|virtqemud:///system virtqemud 7;" "$(S32_CLOSED="1 frozen frozen nothing" s32_closing)"
check "32g: a guest whose agent no longer answers fails, and is not thawed by the stage on a guess" \
	"1 0||virtqemud:///system virtqemud 7;" "$(S32_CLOSED="1 new none nothing" s32_closing)"
check "32g: a run that thawed on a new connection without saying so fails that check" \
	"0 1||virtqemud:///system virtqemud 7;" "$(S32_CLOSED="1 quiet thawed nothing" s32_closing)"
check "32g: a run that says so, and that the guest is still frozen, fails it too" \
	"0 1||virtqemud:///system virtqemud 7;" "$(S32_CLOSED="1 both thawed nothing" s32_closing)"
check "32g: a connection closed after the guest was thawed shows nothing" \
	"N/A||virtqemud:///system virtqemud 7;" "$(S32_CLOSED="1 late thawed nothing" s32_closing)"
check "32g: unless the guest is frozen all the same" \
	"1 1|thawed-by-the-stage|virtqemud:///system virtqemud 7;" "$(S32_CLOSED="1 late frozen nothing" s32_closing)"
check "32g: a run that is not among the daemon's clients shows nothing" \
	"N/A||" "$(S32_CLIENT=missing S32_CLOSED="1 late thawed nothing" s32_closing)"
check "32g: whatever it says of its thaw" "N/A||" "$(S32_CLIENT=missing s32_closing)"
check "32g: unless the guest is frozen all the same" \
	"1 1|thawed-by-the-stage|" "$(S32_CLIENT=missing S32_CLOSED="1 frozen frozen nothing" s32_closing)"
check "32g: a daemon that will not close the connection shows nothing" \
	"N/A||" "$(S32_CLOSES=no S32_CLOSED="1 late thawed nothing" s32_closing)"
check "32g: a guest with no agent is not graded" "N/A||" "$(S32_AGENT=no s32_closing)"
check "32g: with no daemon that virt-admin reaches, no run is made" \
	"$s32_given=N/A" "$(S32_DAEMON=none s32_stage | sed -n '/^stalled-log: the guest is thawed/,$p' | sed 1d | tr '\n' '|' | sed 's/|$//')"
check "32g: nor for a source on another machine" \
	"$s32_given=N/A" "$(SOURCE_URI=qemu+ssh://root@elsewhere/system s32_stage | sed -n '/^stalled-log: the guest is thawed/,$p' | sed 1d | tr '\n' '|' | sed 's/|$//')"
# s32_why -- why the stage did not grade that run: the first six words of the
# reason, which tell one from another.
s32_why() {
	s32_stage >/dev/null
	awk -F'\t' -v label="$s32_given" '$1 == label { print $2 }' "$WORK/s32/reasons" | cut -d' ' -f1-6
}
check "32g: a guest with no agent is said to be why" \
	"the guest could not be frozen," "$(S32_AGENT=no s32_why)"
check "32g: a run that was not found is said to be why" \
	"the run was not found among" "$(S32_CLIENT=missing S32_CLOSED="1 late thawed nothing" s32_why)"
check "32g: a connection closed too late is said to be why" \
	"the connection was closed after the" "$(S32_CLOSED="1 late thawed nothing" s32_why)"
check "32g: no daemon to ask is said to be why" \
	"virt-admin reaches no libvirt daemon on" "$(S32_DAEMON=none s32_why)"
unset -f s32_why
check "32g: a job left on the source fails" 1 "$(S32_CLOSED="1 new thawed job" s32_said "closed-connection: no backup job and no checkpoint of that run are left on the source")"
check "32g: a checkpoint left on the source fails" 1 "$(S32_CLOSED="1 new thawed checkpoint" s32_said "closed-connection: no backup job and no checkpoint of that run are left on the source")"
check "32g: a next sync that copies in full fails" 1 "$(S32_AFTER=full s32_said "closed-connection: the next sync is incremental and verifies")"
unset -f s32_closing
unset s32_job s32_thaw s32_clean s32_next s32_gave s32_limit s32_ends s32_late s32_left s32_back s32_done s32_quick s32_given s32_told

# WHAT THE STAGE STANDS DOWN FOR, before it runs anything.
check "no TAMPER_DISK_DEV: stood down, nothing synced" \
	"precondition=SKIP TAMPER_DISK_DEV unset" "$(TAMPER_DISK_DEV="" s32_stage)"
check "a source that is not running: stood down, nothing synced" \
	"precondition=SKIP source not running" "$(S32_STATE="shut off" s32_stage)"
check "a backup job already running on the source: stood down, nothing synced" \
	"precondition=SKIP a backup job is already running" "$(S32_BUSY=yes s32_stage)"
check "a target that is not shut off: nothing synced" "" "$(S32_TARGET=running s32_stage)"
check "a dry run: nothing synced" "dryrun=SKIP dry run" "$(DRY_RUN=yes s32_stage)"
check "a baseline sync that fails: stood down after it" \
	"ran baseline: |precondition=SKIP baseline sync failed" "$(S32_BASELINE=1 s32_stage | tr '\n' '|' | sed 's/|$//')"

# AND ITS SHAPE: the watcher is started before the run it watches and ended
# after it, whatever that run did.
s32_line() { s32_code | grep -n -- "$1" | sed -n '1s/:.*//p'; }
check "the watcher reads the log of the run held still" 1 \
	"$(s32_code | grep -c 'frozen_start_watch "\$RUN_DIR/logs/\$sc.given-back.log" "\$out" &$')"
check "it is started before that run and ended after it" yes \
	"$([ "$(s32_line 'frozen_start_watch ')" -lt "$(s32_line 'bench_sync "\$sc" given-back ')" ] &&
		[ "$(s32_line 'bench_sync "\$sc" given-back ')" -lt "$(s32_line 'kill "\$watch"')" ] &&
		[ "$(s32_line 'kill "\$watch"')" -lt "$(s32_line 'wait "\$watch"')" ] && echo yes || echo no)"
# WHERE A STAGE HAS TO BE LISTED to be run at all: the list behind `--stages
# all`, the dispatcher, and --help.
check "the stage is in the list of all stages, after stage 31" 1 \
	"$(grep -c '^ALL_STAGES=".*,relay-keepalive,frozen-start[,"]' "$BENCH")"
check "the dispatcher runs it" 1 \
	"$(grep -c '^        frozen-start) stage_frozen_start || stage_rc=\$? ;;$' "$BENCH")"
check "--help lists it as stage 32" 1 \
	"$(grep -c '^ *32  frozen-start$' "$BENCH")"
check "the watcher gives up on a run that never stands still" 1 \
	"$(extract "$BENCH" frozen_start_watch | grep -c 'while \[ \$i -lt 1200 \]; do$')"
unset -f s32_stage s32_said s32_code s32_line stage_frozen_start frozen_start_watch frozen_start_thawed_before frozen_start_kept_ms frozen_start_seconds_frozen frozen_start_left_clean
unset -f frozen_start_admin_uri frozen_start_close_connection frozen_start_guest_state virt-admin s32_process s32_end
unset -f dom_state stage_needs_target_shutoff virsh_uri source_job_export source_own_checkpoints bench_sync bench_sync_ok bench_sync_hint log_reason said freeze thaw fault
unset TAMPER_DISK_DEV SOURCE_URI SOURCE_DOMAIN CONF RUN_DIR RUN_LOG RUN_RC s32_clients s32_closed
eval "$(extract "$BENCH" fo_check)"
eval "$(extract "$BENCH" ungraded_row)"
echo
echo "=== stage 33: a stop signal ends a run through its cleanup ==="
eval "$(extract "$BENCH" stop_signal_run_pid)"
eval "$(extract "$BENCH" stop_signal_send)"
eval "$(extract "$BENCH" stop_signal_after_copy)"
eval "$(extract "$BENCH" stop_signal_ended_clean)"
eval "$(extract "$BENCH" stop_signal_kill_at_commit)"
eval "$(extract "$BENCH" stop_signal_commit_over)"
eval "$(extract "$BENCH" stop_signal_disk_ahead)"
eval "$(extract "$BENCH" stop_signal_record_names)"
eval "$(extract "$BENCH" stop_signal_replica_state)"
eval "$(extract "$BENCH" stop_signal_killed_in_commit)"
eval "$(extract "$BENCH" stop_signal_delta_patterns)"
eval "$(extract "$BENCH" stop_signal_delta_files)"
eval "$(extract "$BENCH" stop_signal_remove_delta_files)"
eval "$(extract "$BENCH" stop_signal_plant_delta_file)"
eval "$(extract "$BENCH" stop_signal_aside_files)"
eval "$(extract "$BENCH" stop_signal_aside_pair)"
eval "$(extract "$BENCH" stop_signal_sets_aside)"
eval "$(extract "$BENCH" stop_signal_set_aside_under)"
eval "$(extract "$BENCH" stop_signal_stopped_rebuild)"
eval "$(extract "$BENCH" replica_incomplete)"
eval "$(extract "$BENCH" replica_incomplete_key)"
eval "$(extract "$BENCH" stop_signal_hold_begin)"
eval "$(extract "$BENCH" stop_signal_hold_alive)"
eval "$(extract "$BENCH" stop_signal_hold_end)"
eval "$(extract "$BENCH" frozen_start_left_clean)"
eval "$(extract "$BENCH" frozen_start_guest_state)"
eval "$(extract "$BENCH" stage_stop_signal)"
log() { :; }
warn() { :; }
DRY_RUN=no

# WHICH PROCESS IS THE RUN, among processes that are played: two files that do
# nothing, one of them called vmsync as the binary of the bench is.
s33_bin="$WORK/s33-bin"
s33_prom="$WORK/s33-prom"
mkdir -p "$s33_bin" "$s33_prom"
printf '#!/bin/bash\nwhile :; do sleep 1; done\n' >"$s33_bin/vmsync"
cp "$s33_bin/vmsync" "$s33_bin/s33-other"
chmod +x "$s33_bin/vmsync" "$s33_bin/s33-other"
VMSYNC_BIN="$s33_bin/vmsync"
# s33_process BINARY PROM -- start BINARY with PROM as its metrics file, and
# print its process id once its command line shows.
s33_process() {
	"$1" -source-domain s33 -prometheus-textfile "$2" -io-depth 8 >/dev/null 2>&1 &
	local pid=$! i=0
	until tr '\0' ' ' 2>/dev/null <"/proc/$pid/cmdline" | grep -q -- " $2 "; do
		sleep 0.02
		i=$((i + 1))
		[ "$i" -lt 250 ] || break
	done
	echo "$pid"
}
# s33_end PID... -- end played processes. kill is played further down, so the
# shell's own is asked for by name here.
s33_end() {
	builtin kill -KILL "$@" 2>/dev/null
	wait "$@" 2>/dev/null
}
s33_run="$(s33_process "$s33_bin/vmsync" "$s33_prom/stop-signal.two-signals.prom")"
s33_second="$(s33_process "$s33_bin/vmsync" "$s33_prom/stop-signal.frozen.prom")"
s33_near="$(s33_process "$s33_bin/vmsync" "$s33_prom/stop-signal.near.prom.old")"
s33_not="$(s33_process "$s33_bin/s33-other" "$s33_prom/stop-signal.elsewhere.prom")"
check "the run is the vmsync whose command line names its metrics file" "$s33_run" \
	"$(stop_signal_run_pid "$s33_prom/stop-signal.two-signals.prom")"
check "and not another vmsync, which names its own" "$s33_second" \
	"$(stop_signal_run_pid "$s33_prom/stop-signal.frozen.prom")"
check "a metrics file no process names: no run" "" "$(stop_signal_run_pid "$s33_prom/stop-signal.absent.prom")"
check "an argument that only begins like the file is not it" "" "$(stop_signal_run_pid "$s33_prom/stop-signal.near.prom")"
check "a process that names the file and is not vmsync is not the run" "" \
	"$(stop_signal_run_pid "$s33_prom/stop-signal.elsewhere.prom")"
check "no vmsync at all does not end the stage, under the bench's own shell options" "went on:" \
	"$(set -euo pipefail; VMSYNC_BIN=/nowhere/s33-no-such-binary; pid="$(stop_signal_run_pid "$s33_prom/x")"; echo "went on:$pid")"

# HOW THE STAGE SENDS ITS SIGNALS. kill is played: what a watcher asks to be
# sent is noted in $s33_killed and nothing is sent, so the count is exact
# however busy this machine is. S33_KILL=gone plays a run that is no longer
# there.
s33_killed="$WORK/s33-killed"
kill() {
	printf '%s\n' "$*" >>"$s33_killed"
	[ "${S33_KILL:-there}" = there ]
}
s33_log="$WORK/s33-watch.log"
s33_out="$WORK/s33-watch.out"
s33_says='2026/12/28 10:00:00 WARNING TEST FAULT stall-after-backup-start: the backup job has started and the guest is thawed'
# s33_ended PID -- wait for the watcher PID, and end it when it is still there
# after five seconds: one that waits for a line that never comes waits for ten
# minutes.
s33_ended() {
	local n=0
	while builtin kill -0 "$1" 2>/dev/null && [ "$n" -lt 50 ]; do
		sleep 0.1
		n=$((n + 1))
	done
	builtin kill "$1" 2>/dev/null
	wait "$1" 2>/dev/null
}
# s33_sender PROM COUNT -- the watcher, under the shell options bench.sh runs
# with: a command that fails there ends it, and it would send nothing.
s33_sender() {
	(
		set -euo pipefail
		stop_signal_send "$s33_log" 'TEST FAULT stall-after-backup-start' "$1" "$2" "$s33_out"
	) &
}
# s33_send PROM COUNT -- what the watcher does for a run that says it stands still
s33_send() {
	rm -f "$s33_out"
	: >"$s33_killed"
	echo "$s33_says" >"$s33_log"
	s33_sender "$1" "$2"
	s33_ended $!
	printf '%s|%s' "$(cat "$s33_out" 2>/dev/null)" "$(tr '\n' ';' <"$s33_killed")"
}
check "the run is sent as many stop signals as asked, and how many is written" \
	"sent=2|-TERM $s33_run;-TERM $s33_run;" "$(s33_send "$s33_prom/stop-signal.two-signals.prom" 2)"
check "five when five are asked for" \
	"sent=5|-TERM $s33_run;-TERM $s33_run;-TERM $s33_run;-TERM $s33_run;-TERM $s33_run;" \
	"$(s33_send "$s33_prom/stop-signal.two-signals.prom" 5)"
check "a run that is not found is sent nothing, and that is written" "sent=0|" \
	"$(s33_send "$s33_prom/stop-signal.absent.prom" 2)"
check "a signal that could not be sent is not counted, and no other is tried" "sent=0|-TERM $s33_run;" \
	"$(S33_KILL=gone s33_send "$s33_prom/stop-signal.two-signals.prom" 2)"
# It waits for the run to say the line it was given, and acts on it once.
rm -f "$s33_out"
: >"$s33_killed"
echo '2026/12/28 10:00:00 WARNING TEST FAULT slow-backup-start: libvirt has started the backup job' >"$s33_log"
s33_sender "$s33_prom/stop-signal.two-signals.prom" 2
s33_watch=$!
sleep 0.5
check "nothing is sent before the run says the line the watcher waits for" "|" \
	"$(cat "$s33_out" 2>/dev/null)|$(cat "$s33_killed")"
echo "$s33_says" >>"$s33_log"
s33_ended "$s33_watch"
check "and it is once the run does, once" "sent=2|-TERM $s33_run;-TERM $s33_run;" \
	"$(cat "$s33_out" 2>/dev/null)|$(tr '\n' ';' <"$s33_killed")"
# How many were sent is on record from the first one on: a run that ends at
# once has the stage end the watcher before it has finished.
s33_sent_code="$(extract "$BENCH" stop_signal_send | grep -v '^[[:space:]]*#')"
check "what was sent is written as each signal goes, and nothing follows the last" \
	'[ "$sent" = 0 ] || sleep 0.03|kill -TERM "$pid" 2>/dev/null || break|sent=$((sent + 1))|printf '"'"'sent=%s\n'"'"' "$sent" >"$out"|done|return 0' \
	"$(printf '%s\n' "$s33_sent_code" | sed -n '/while \[ -n "\$pid" \]/,/return 0/p' | sed 1d | sed 's/^[[:space:]]*//' | tr '\n' '|' | sed 's/|$//')"
check "it looks a hundred times a second: what 33e signals a run for lasts a moment" 1 \
	"$(printf '%s\n' "$s33_sent_code" | grep -c '^		sleep 0.01$')"
check "the watcher gives up on a run that never says so" 1 \
	"$(printf '%s\n' "$s33_sent_code" | grep -c 'while \[ \$i -lt 60000 \]; do$')"
unset s33_sent_code
unset -f s33_send s33_sender

# THE SIGNAL AT THE END OF THE COPY: one, when every disk the run reads is
# said to be complete.
s33_reads='2026/12/28 10:00:01 INFO reading disk via libvirt backup NBD tcp export disk='
s33_complete='2026/12/28 10:00:02 INFO disk sync complete disk='
# s33_copier PROM -- that watcher, under the shell options bench.sh runs with
s33_copier() {
	(
		set -euo pipefail
		stop_signal_after_copy "$s33_log" "$1" "$s33_out"
	) &
}
# s33_copy PROM LINE... -- what the watcher has done half a second after it
# was started on a log of those lines
s33_copy() {
	local prom="$1" pid n=0
	shift
	rm -f "$s33_out"
	: >"$s33_killed"
	printf '%s\n' "$@" >"$s33_log"
	s33_copier "$prom"
	pid=$!
	until [ -s "$s33_out" ] || [ "$n" -ge 25 ]; do
		sleep 0.02
		n=$((n + 1))
	done
	# A moment more: a watcher that went on after its signal would send another.
	sleep 0.1
	builtin kill "$pid" 2>/dev/null
	wait "$pid" 2>/dev/null
	printf '%s|%s' "$(cat "$s33_out" 2>/dev/null)" "$(tr '\n' ';' <"$s33_killed")"
}
s33_mine="$s33_prom/stop-signal.two-signals.prom"
check "a run whose every disk is complete is sent one stop signal" "sent=1|-TERM $s33_run;" \
	"$(s33_copy "$s33_mine" "${s33_reads}vda" "${s33_reads}vdb" "${s33_complete}vdb" "${s33_complete}vda")"
check "a run with one disk too" "sent=1|-TERM $s33_run;" \
	"$(s33_copy "$s33_mine" "${s33_reads}vda" "${s33_complete}vda")"
check "one whose last disk is not complete is sent nothing" "|" \
	"$(s33_copy "$s33_mine" "${s33_reads}vda" "${s33_reads}vdb" "${s33_complete}vdb")"
check "nor one that has not said which disks it reads" "|" \
	"$(s33_copy "$s33_mine" "${s33_complete}vda" "${s33_complete}vdb")"
check "nor one that has said nothing yet" "|" "$(s33_copy "$s33_mine" "")"
check "a run that is not found is sent nothing, and that is written" "sent=0|" \
	"$(s33_copy "$s33_prom/stop-signal.absent.prom" "${s33_reads}vda" "${s33_complete}vda")"
check "a signal that could not be sent is written as not sent" "sent=0|-TERM $s33_run;" \
	"$(S33_KILL=gone s33_copy "$s33_mine" "${s33_reads}vda" "${s33_complete}vda")"
# A log that is not there yet is waited for.
rm -f "$s33_out" "$s33_log"
: >"$s33_killed"
s33_copier "$s33_mine"
s33_watch=$!
sleep 0.3
check "a run that has no log yet is waited for" "|" "$(cat "$s33_out" 2>/dev/null)|$(cat "$s33_killed")"
printf '%s\n' "${s33_reads}vda" "${s33_complete}vda" >"$s33_log"
s33_ended "$s33_watch"
check "and signalled once its log says its disks are complete" "sent=1|-TERM $s33_run;" \
	"$(cat "$s33_out" 2>/dev/null)|$(tr '\n' ';' <"$s33_killed")"
s33_copy_code="$(extract "$BENCH" stop_signal_after_copy | grep -v '^[[:space:]]*#')"
check "it looks a hundred times a second: what it waits for lasts a moment" 1 \
	"$(printf '%s\n' "$s33_copy_code" | grep -c '^		sleep 0.01$')"
check "the watcher gives up on a run that never completes" 1 \
	"$(printf '%s\n' "$s33_copy_code" | grep -c 'while \[ \$i -lt 60000 \]; do$')"
unset s33_copy_code

# THE KILL OF 33f: SIGKILL, once, when the run says that it commits.
s33_commits='2026/12/28 10:00:03 INFO Committing changes to base image=/r/vda.qcow2 disk=vda'
# s33_killer PROM -- that watcher, under the shell options bench.sh runs with
s33_killer() {
	(
		set -euo pipefail
		stop_signal_kill_at_commit "$s33_log" "$1"
	) &
}
# s33_kill PROM LINE... -- how the watcher ended and what it asked to be sent,
# a moment after it asked for something, or half a second after it was started
# on a log of those lines. It ends by itself (0) once its work is done, and is
# ended here (143) while it still waits.
s33_kill() {
	local prom="$1" pid n=0 rc
	shift
	: >"$s33_killed"
	printf '%s\n' "$@" >"$s33_log"
	s33_killer "$prom"
	pid=$!
	until [ -s "$s33_killed" ] || [ "$n" -ge 25 ]; do
		sleep 0.02
		n=$((n + 1))
	done
	# A moment more: a watcher that went on after its kill would send another.
	sleep 0.1
	builtin kill "$pid" 2>/dev/null
	wait "$pid" 2>/dev/null
	rc=$?
	printf '%s|%s' "$rc" "$(tr '\n' ';' <"$s33_killed")"
}
check "a run that says it commits is killed once, with the signal no cleanup answers, and the watcher is done" "0|-KILL $s33_run;" \
	"$(s33_kill "$s33_mine" "${s33_reads}vda" "${s33_complete}vda" "$s33_commits")"
check "a run that commits two disks is killed at the first" "0|-KILL $s33_run;" \
	"$(s33_kill "$s33_mine" "$s33_commits" "${s33_commits//vda/vdb}")"
check "one that has not said it commits is not killed, and is still watched" "143|" \
	"$(s33_kill "$s33_mine" "${s33_reads}vda" "${s33_complete}vda")"
check "nor is one that says it is NOT committing" "143|" \
	"$(s33_kill "$s33_mine" '2026/12/28 10:00:03 WARNING not committing: some disks did not produce a verified delta')"
check "no run that names the metrics file: nothing is killed, and the watcher is done" "0|" \
	"$(s33_kill "$s33_prom/stop-signal.absent.prom" "$s33_commits")"
check "a kill that could not be sent ends the watcher in order, under the bench's own shell options" "0|-KILL $s33_run;" \
	"$(S33_KILL=gone s33_kill "$s33_mine" "$s33_commits")"
: >"$s33_killed"
rm -f "$s33_log"
s33_killer "$s33_mine"
s33_watch=$!
sleep 0.3
check "a run that has no log yet is waited for" "" "$(cat "$s33_killed")"
echo "$s33_commits" >"$s33_log"
s33_ended "$s33_watch"
check "and killed once its log says it commits" "-KILL $s33_run;" "$(tr '\n' ';' <"$s33_killed")"
s33_kill_code="$(extract "$BENCH" stop_signal_kill_at_commit | grep -v '^[[:space:]]*#')"
check "it looks a hundred times a second: a commit can be over in less" 1 \
	"$(printf '%s\n' "$s33_kill_code" | grep -c '^		sleep 0.01$')"
check "the watcher gives up on a run that never commits" 1 \
	"$(printf '%s\n' "$s33_kill_code" | grep -c 'while \[ \$i -lt 60000 \]; do$')"
unset s33_kill_code s33_commits
unset -f s33_kill s33_killer
unset -f s33_copy s33_copier s33_ended kill
s33_end "$s33_run" "$s33_second" "$s33_near" "$s33_not"
unset s33_run s33_second s33_near s33_not s33_mine s33_watch s33_killed s33_out s33_says s33_reads s33_complete

# WHICH DISKS A COMMIT RECORD NAMES.
# s33_names RECORD DEV -- what stop_signal_record_names answers
s33_names() {
	local rc=0
	stop_signal_record_names "$1" "$2" || rc=$?
	echo "$rc"
}
check "a record names the disk it lists" 0 "$(s33_names vda vda)"
check "and each of several" "0 0 0" "$(s33_names vda,vdb,vdc vda) $(s33_names vda,vdb,vdc vdb) $(s33_names vda,vdb,vdc vdc)"
check "it does not name a disk whose name only begins or ends like one it lists" "1 1 1" \
	"$(s33_names vdaa,vdb vda) $(s33_names xvda vda) $(s33_names vda vd)"
check "an empty record names no disk" 1 "$(s33_names "" vda)"
unset -f s33_names

# IS A DISK OF THE REPLICA NEWER THAN THE TIME ON RECORD FOR IT. Played: the
# replica records S33_STAMPS, the source has the disks S33_DEVS, each at
# /r/<dev>.qcow2 on the target, and the target says each file's time out of
# $s33_times, with the carriage return a remote shell can end a line with.
# Anything else it is asked is noted in $s33_odd, and whatever the function
# says beside its answer in $s33_noise.
TARGET_URI=qemu+ssh://root@target/system
TARGET_DOMAIN=s33-tgt
TARGET_HOST=target
s33_times="$WORK/s33-times"
s33_odd="$WORK/s33-odd"
s33_noise="$WORK/s33-noise"
: >"$s33_noise"
vmsync_meta_field() { [ "$1 $2 $3" != "$TARGET_URI $TARGET_DOMAIN replica_written_at" ] || printf '%s' "${S33_STAMPS-vda=100,vdb=200}"; }
source_qcow_devs() { printf '%s\n' ${S33_DEVS-vda vdb}; }
disk_source_path() {
	[ "${S33_NOPATH:-no}" = no ] || return 1
	[ "$1 $2" != "$TARGET_URI $TARGET_DOMAIN" ] || printf '/r/%s.qcow2' "$3"
}
ssh_host_cmd() {
	if [ "$#" != 5 ] || [ "$1 $2 $3 $4" != "$TARGET_HOST stat -c %Y" ]; then
		echo "asked: $*" >>"$s33_odd"
		return 1
	fi
	[ "${S33_UNREACHABLE:-no}" = no ] || return 255
	sed -n "s|^$5 \(.*\)\$|\1\r|p" "$s33_times"
}
# s33_ahead FILE-AND-TIME... -- what stop_signal_disk_ahead says, and how it
# ends, for a target with those files, under the bench's own shell options
s33_ahead() {
	printf '%s\n' "$@" >"$s33_times"
	(
		set -euo pipefail
		stop_signal_disk_ahead
	) 2>>"$s33_noise"
	echo "|$?"
}
check "no disk is ahead of the time on record for it" "|0" "$(s33_ahead "/r/vda.qcow2 100" "/r/vdb.qcow2 200")"
check "a disk whose file is newer is" "vdb|0" "$(s33_ahead "/r/vda.qcow2 100" "/r/vdb.qcow2 201")"
check "of two, the first is said" "vda|0" "$(s33_ahead "/r/vda.qcow2 101" "/r/vdb.qcow2 201")"
check "an older file is not ahead" "|0" "$(s33_ahead "/r/vda.qcow2 99" "/r/vdb.qcow2 199")"
check "each disk is held against its own time: a file newer than another disk's time is not ahead" "|0" \
	"$(s33_ahead "/r/vda.qcow2 100" "/r/vdb.qcow2 150")"
check "a disk the replica records no time for is not judged" "|0" \
	"$(S33_STAMPS="vda=100" s33_ahead "/r/vda.qcow2 100" "/r/vdb.qcow2 999")"
check "nor one whose recorded time is not a number" "|0" \
	"$(S33_STAMPS="vda=soon,vdb=200" s33_ahead "/r/vda.qcow2 999" "/r/vdb.qcow2 200")"
check "a disk is not given the time of one whose name only begins like its own" "|0" \
	"$(S33_DEVS="vd" S33_STAMPS="vda=100" s33_ahead "/r/vd.qcow2 999")"
check "a file whose time the target does not say is not ahead" "|0" "$(s33_ahead "/r/vdb.qcow2 200")"
check "a replica that records no time at all: nothing is ahead" "|0" \
	"$(S33_STAMPS="" s33_ahead "/r/vda.qcow2 999" "/r/vdb.qcow2 999")"
check "a source whose disks cannot be listed: nothing is ahead, and the stage goes on" "|0" \
	"$(S33_DEVS="" s33_ahead "/r/vda.qcow2 999")"
check "a disk whose file on the target cannot be found out: nothing is ahead, and the stage goes on" "|0" \
	"$(S33_NOPATH=yes s33_ahead "/r/vda.qcow2 999" "/r/vdb.qcow2 999")"
check "a target that cannot be asked: nothing is ahead, and the stage goes on" "|0" \
	"$(S33_UNREACHABLE=yes s33_ahead "/r/vda.qcow2 999" "/r/vdb.qcow2 999")"
check "the target is asked for the time of a disk file, and for nothing else" "" "$(cat "$s33_odd" 2>/dev/null)"
check "and whatever was missing, the function said nothing beside its answer" "" "$(cat "$s33_noise")"
unset -f s33_ahead source_qcow_devs
unset s33_times s33_odd

# HAS THE COMMIT A KILLED RUN LEFT ENDED. Played: the target lists a qemu-img
# that commits into S33_COMMITS_INTO the first S33_COMMITS_FOR times it is
# asked, and none after that. Every question is noted, and every wait.
s33_asked="$WORK/s33-asked"
s33_slept="$WORK/s33-slept"
target_disk_paths() { printf '%s\n' ${S33_PATHS-/r/vda.qcow2 /r/vdb.qcow2}; }
ssh_host_cmd() {
	echo "$*" >>"$s33_asked"
	[ "$(wc -l <"$s33_asked")" -gt "${S33_COMMITS_FOR:-0}" ] ||
		printf '4242 qemu-img commit -b %s %s_vmsync-cpt-1\n' "${S33_COMMITS_INTO:-/r/vdb.qcow2}" "${S33_COMMITS_INTO:-/r/vdb.qcow2}"
}
sleep() { echo "$1" >>"$s33_slept"; }
# s33_over -- how stop_signal_commit_over ended, how often it asked the target
# and how often it waited, under the bench's own shell options
s33_over() {
	: >"$s33_asked"
	: >"$s33_slept"
	(
		set -euo pipefail
		stop_signal_commit_over
	)
	printf '%s|asked %s|waited %s' "$?" "$(wc -l <"$s33_asked" | tr -d ' ')" "$(wc -l <"$s33_slept" | tr -d ' ')"
}
check "no qemu-img on the target: it does not wait" "0|asked 1|waited 0" "$(s33_over)"
check "one that commits into a disk of the replica is waited for until it is gone" "0|asked 4|waited 3" "$(S33_COMMITS_FOR=3 s33_over)"
check "a second at a time" "1 1 1" "$(S33_COMMITS_FOR=3 s33_over >/dev/null; tr '\n' ' ' <"$s33_slept" | sed 's/ $//')"
check "one that commits into the disk of another replica is not waited for" "0|asked 1|waited 0" \
	"$(S33_COMMITS_FOR=3 S33_COMMITS_INTO=/r/other.qcow2 s33_over)"
check "a commit that never ends is given up on after two minutes, and the stage goes on" "0|asked 120|waited 120" \
	"$(S33_COMMITS_FOR=1000 s33_over)"
check "a replica whose disks cannot be listed is not waited for" "0|asked 1|waited 0" \
	"$(S33_PATHS="" S33_COMMITS_FOR=3 s33_over)"
check "the target is asked for its qemu-img processes by name, with their command lines" \
	"$TARGET_HOST pgrep -a -x qemu-img || true" "$(s33_over >/dev/null; cat "$s33_asked")"
unset -f s33_over sleep

# WHAT A SYNC THAT STANDS DOWN HAS TO LEAVE AS IT FOUND IT. Played: the
# replica's two records, and a target that answers with three files.
vmsync_meta_field() {
	case "$1 $2 $3" in
	"$TARGET_URI $TARGET_DOMAIN replica_committing") printf '%s' "${S33_RECORD-vdb}" ;;
	"$TARGET_URI $TARGET_DOMAIN replica_written_at") printf '%s' "${S33_STAMPS-vda=100,vdb=200}" ;;
	esac
}
ssh_host_cmd() {
	echo "$*" >"$s33_asked"
	printf '%s\n' "/r/vda.qcow2 4096 100" "/r/vdb.qcow2 8192 207" "/r/vdb.qcow2_vmsync-cpt-1 512 205"
}
check "it is the record of the commit, the recorded times, and each disk file and delta with its size and its time" \
	"vdb|vda=100,vdb=200|/r/vda.qcow2 4096 100;/r/vdb.qcow2 8192 207;/r/vdb.qcow2_vmsync-cpt-1 512 205;" \
	"$(set -euo pipefail; stop_signal_replica_state)"
check "the target is asked about every disk file, and about whatever is named like a delta beside it" \
	"$TARGET_HOST stat -c '%n %s %Y'  '/r/vda.qcow2' '/r/vda.qcow2'_* '/r/vdb.qcow2' '/r/vdb.qcow2'_*" \
	"$(stop_signal_replica_state >/dev/null; cat "$s33_asked")"
check "a replica whose disks cannot be listed: the two records, and the target is not asked" "vdb|vda=100,vdb=200||not asked" \
	"$(rm -f "$s33_asked"; S33_PATHS="" stop_signal_replica_state; [ -e "$s33_asked" ] || echo "|not asked")"
# And what a target makes of that question, asked of this machine: a disk
# file, a delta beside it, and a file beside it that is neither.
s33_r="$WORK/s33-r"
mkdir -p "$s33_r"
printf 'base' >"$s33_r/vda.qcow2"
printf 'delta!' >"$s33_r/vda.qcow2_vmsync-cpt-1"
printf 'aside' >"$s33_r/vda.qcow2.vmsync-replaced-1"
touch -d @1700000000 "$s33_r/vda.qcow2"
touch -d @1700000007 "$s33_r/vda.qcow2_vmsync-cpt-1"
ssh_host_cmd() {
	shift
	sh -c "$*"
}
check "a disk file and its delta are listed with their sizes and times, and a file beside them that is neither is not" \
	"vdb|vda=100,vdb=200|$s33_r/vda.qcow2 4 1700000000;$s33_r/vda.qcow2_vmsync-cpt-1 6 1700000007;" \
	"$(S33_PATHS="$s33_r/vda.qcow2" stop_signal_replica_state)"
rm -f "$s33_r/vda.qcow2_vmsync-cpt-1"
: >"$s33_noise"
check "a disk file with no delta beside it is listed alone: the function ends in order under the bench's own shell options, and says nothing else" \
	"vdb|vda=100,vdb=200|$s33_r/vda.qcow2 4 1700000000;|0|" \
	"$( (set -euo pipefail; S33_PATHS="$s33_r/vda.qcow2" stop_signal_replica_state) 2>"$s33_noise"; echo "|$?|$(cat "$s33_noise")")"

# THE DELTA FILES BESIDE THE REPLICA'S DISKS: found, removed and planted on
# this machine. One disk has none, a second has two, of two chains of
# checkpoints, and a third is not there at all.
printf 'base' >"$s33_r/vdb.qcow2"
printf 'delta!' >"$s33_r/vdb.qcow2_vmsync-cpt-2612281445-2fac-000007"
printf 'older' >"$s33_r/vdb.qcow2_vmsync-cpt-2501010000-9abc-000001"
printf 'other' >"$s33_r/vdb.qcow2_other"
s33_three="$s33_r/vda.qcow2 $s33_r/vdb.qcow2 $s33_r/vdc.qcow2"
check "one pattern for each disk of the replica: the disk's own name, quoted, and after it what the name of a delta file goes on with" \
	" '/r/vda.qcow2'_vmsync-cpt-* '/r/vdb.qcow2'_vmsync-cpt-*" "$(stop_signal_delta_patterns)"
check "a replica whose disks cannot be listed has no pattern" "" "$(S33_PATHS="" stop_signal_delta_patterns)"
check "the delta files beside the disks are listed on one line: not a disk file, not a disk that was set aside, not a file that is named otherwise" \
	"$s33_r/vdb.qcow2_vmsync-cpt-2501010000-9abc-000001 $s33_r/vdb.qcow2_vmsync-cpt-2612281445-2fac-000007" \
	"$(S33_PATHS="$s33_three" stop_signal_delta_files)"
: >"$s33_noise"
check "a replica with no delta file: nothing, the function ends in order under the bench's own shell options, and says nothing else" "|0|" \
	"$( (set -euo pipefail; S33_PATHS="$s33_r/vda.qcow2 $s33_r/vdc.qcow2" stop_signal_delta_files) 2>"$s33_noise"; echo "|$?|$(cat "$s33_noise")")"
check "a replica whose disks cannot be listed: nothing, and the target is not asked" "not asked" \
	"$(rm -f "$s33_asked"; ssh_host_cmd() { echo "$*" >"$s33_asked"; }; S33_PATHS="" stop_signal_delta_files; [ -e "$s33_asked" ] || echo "not asked")"
check "the target is asked for them by the patterns, and by nothing wider" "$TARGET_HOST ls -d  '/r/vda.qcow2'_vmsync-cpt-* '/r/vdb.qcow2'_vmsync-cpt-*" \
	"$(ssh_host_cmd() { echo "$*" >"$s33_asked"; }; stop_signal_delta_files >/dev/null; cat "$s33_asked")"
check "removing them takes away the delta files of every disk, and nothing else" \
	"vda.qcow2 vda.qcow2.vmsync-replaced-1 vdb.qcow2 vdb.qcow2_other" \
	"$(S33_PATHS="$s33_three" stop_signal_remove_delta_files; cd "$s33_r" && echo *)"
: >"$s33_noise"
check "with none left it still ends in order, and says nothing" "|0|" \
	"$( (set -euo pipefail; S33_PATHS="$s33_three" stop_signal_remove_delta_files) 2>"$s33_noise"; echo "|$?|$(cat "$s33_noise")")"
check "a replica whose disks cannot be listed: the target is not asked to remove anything" "not asked" \
	"$(rm -f "$s33_asked"; ssh_host_cmd() { echo "$*" >"$s33_asked"; }; S33_PATHS="" stop_signal_remove_delta_files; [ -e "$s33_asked" ] || echo "not asked")"
check "the target is asked to remove what the patterns match, and nothing wider" "$TARGET_HOST rm -f  '/r/vda.qcow2'_vmsync-cpt-* '/r/vdb.qcow2'_vmsync-cpt-*" \
	"$(ssh_host_cmd() { echo "$*" >"$s33_asked"; }; stop_signal_remove_delta_files; cat "$s33_asked")"
check "a planted file is empty, sits beside the disk it is given, and is named as a delta file is" \
	"0 $s33_r/vda.qcow2_vmsync-cpt-bench-planted" \
	"$(stop_signal_plant_delta_file "$s33_r/vda.qcow2"; stat -c '%s %n' "$s33_r"/vda.qcow2_* 2>/dev/null)"
check "so it is one of the delta files the stage finds, and the only one now" "$s33_r/vda.qcow2_vmsync-cpt-bench-planted" \
	"$(S33_PATHS="$s33_three" stop_signal_delta_files)"
check "planting says nothing" "" "$(stop_signal_plant_delta_file "$s33_r/vda.qcow2" 2>&1)"
check "what a target says while it removes or plants is not passed on" "" \
	"$(ssh_host_cmd() { echo said; echo warned >&2; }; stop_signal_remove_delta_files 2>&1; stop_signal_plant_delta_file /r/vda.qcow2 2>&1)"
check "nor is what it warns of while it lists" "/r/vdb.qcow2_vmsync-cpt-1" \
	"$(ssh_host_cmd() { echo /r/vdb.qcow2_vmsync-cpt-1; echo warned >&2; }; stop_signal_delta_files 2>&1)"
check "a target that answers none of the three does not end the stage" "went on" \
	"$( (set -euo pipefail; ssh_host_cmd() { return 1; }; stop_signal_plant_delta_file /nowhere/x; stop_signal_remove_delta_files; stop_signal_delta_files; echo "went on") 2>&1)"

# WHAT A REBUILD SET ASIDE FOR A DISK, listed on this machine: the disk under
# its new name and a delta file that went with it, and neither the disk that
# is there now nor a file that lies beside it.
printf 'x' >"$s33_r/vda.qcow2.vmsync-replaced-1_vmsync-cpt-bench-planted"
check "what is set aside for a disk is listed one name to a line: the disk under its new name, then the delta file that went with it" \
	"$s33_r/vda.qcow2.vmsync-replaced-1|$s33_r/vda.qcow2.vmsync-replaced-1_vmsync-cpt-bench-planted" \
	"$(stop_signal_aside_files "$s33_r/vda.qcow2" | tr '\n' '|' | sed 's/|$//')"
: >"$s33_noise"
check "a disk with nothing set aside: nothing, the function ends in order under the bench's own shell options, and says nothing else" "|0|" \
	"$( (set -euo pipefail; stop_signal_aside_files "$s33_r/vdb.qcow2") 2>"$s33_noise"; echo "|$?|$(cat "$s33_noise")")"
check "the target is asked for them by the disk's own name, quoted, and what a rebuild puts after it" "$TARGET_HOST ls -1d '/r/vda.qcow2'.vmsync-replaced-*" \
	"$(ssh_host_cmd() { echo "$*" >"$s33_asked"; }; stop_signal_aside_files /r/vda.qcow2 >/dev/null; cat "$s33_asked")"
check "what a target warns of while it lists them is not passed on" "/r/vda.qcow2.vmsync-replaced-1" \
	"$(ssh_host_cmd() { echo /r/vda.qcow2.vmsync-replaced-1; echo warned >&2; }; stop_signal_aside_files /r/vda.qcow2 2>&1)"
check "a target that does not answer does not end the stage" "went on" \
	"$( (set -euo pipefail; ssh_host_cmd() { return 1; }; stop_signal_aside_files /nowhere/x; echo "went on") 2>&1)"

# AND WHETHER THAT IS THE PAIR 33i ASKS FOR: the disk under one stamp, and under
# that same name the file the stage planted beside it.
s33_pair() { if stop_signal_aside_pair "$1" "$2"; then echo yes; else echo no; fi; }
s33_a="/r/vda.qcow2.vmsync-replaced-1766900123"
check "the disk set aside and, under its name, the planted file: that is the pair" yes \
	"$(s33_pair /r/vda.qcow2 "$s33_a"$'\n'"${s33_a}_vmsync-cpt-bench-planted")"
check "the disk alone is not: the file was removed, or stayed where it was" no "$(s33_pair /r/vda.qcow2 "$s33_a")"
check "nor is the file alone" no "$(s33_pair /r/vda.qcow2 "${s33_a}_vmsync-cpt-bench-planted")"
check "nor is nothing at all" no "$(s33_pair /r/vda.qcow2 "")"
check "a file set aside under another stamp than its disk's is not" no \
	"$(s33_pair /r/vda.qcow2 "$s33_a"$'\n'"/r/vda.qcow2.vmsync-replaced-1766900124_vmsync-cpt-bench-planted")"
check "a file that kept another name is not" no \
	"$(s33_pair /r/vda.qcow2 "$s33_a"$'\n'"${s33_a}_vmsync-cpt-other")"
check "a third file set aside is not: an older set, or a second file" no \
	"$(s33_pair /r/vda.qcow2 "/r/vda.qcow2.vmsync-replaced-1766900000"$'\n'"$s33_a"$'\n'"${s33_a}_vmsync-cpt-bench-planted")"
check "nor is one after the pair" no \
	"$(s33_pair /r/vda.qcow2 "$s33_a"$'\n'"${s33_a}_vmsync-cpt-bench-planted"$'\n'"${s33_a}_vmsync-cpt-z")"
check "nor is one between the two: a second delta file that was set aside with the disk" no \
	"$(s33_pair /r/vda.qcow2 "$s33_a"$'\n'"${s33_a}_vmsync-cpt-a"$'\n'"${s33_a}_vmsync-cpt-bench-planted")"
check "a stamp that is not a number is not one a rebuild wrote" no \
	"$(s33_pair /r/vda.qcow2 "/r/vda.qcow2.vmsync-replaced-keep"$'\n'"/r/vda.qcow2.vmsync-replaced-keep_vmsync-cpt-bench-planted")"
check "nor is no stamp at all" no \
	"$(s33_pair /r/vda.qcow2 "/r/vda.qcow2.vmsync-replaced-"$'\n'"/r/vda.qcow2.vmsync-replaced-_vmsync-cpt-bench-planted")"
check "the pair of another disk is not this disk's" no \
	"$(s33_pair /r/vda.qcow2 "/r/vdb.qcow2.vmsync-replaced-1766900123"$'\n'"/r/vdb.qcow2.vmsync-replaced-1766900123_vmsync-cpt-bench-planted")"
check "a disk whose name holds a space or a pattern character is taken as it is written" "yes no" \
	"$(s33_pair '/r/v d[a]*.qcow2' "/r/v d[a]*.qcow2.vmsync-replaced-7"$'\n'"/r/v d[a]*.qcow2.vmsync-replaced-7_vmsync-cpt-bench-planted") $(s33_pair '/r/v d[a]*.qcow2' "/r/v daX.qcow2.vmsync-replaced-7"$'\n'"/r/v daX.qcow2.vmsync-replaced-7_vmsync-cpt-bench-planted")"
check "asked outside a condition under the bench's own shell options, a pair that is not one ends nothing it is not asked to" "1 went on" \
	"$( (set -euo pipefail; stop_signal_aside_pair /r/vda.qcow2 "$s33_a" || echo "$? went on") 2>&1)"
unset -f s33_pair

# AND WHICH DISKS OF THE REPLICA ARE NOT SET ASIDE UNDER THE STAMP ITS RECORD
# NAMES, which is what 33k asks of a rebuild that was told to stop.
# s33_under STAMP FILE... -- what stop_signal_set_aside_under answers for a
# replica of two disks on a target where those files are set aside
s33_under() {
	local stamp="$1"
	shift
	printf '%s\n' "$@" >"$WORK/s33-under"
	(
		target_disk_paths() { printf '/r/vda.qcow2\n/r/vdb.qcow2\n'; }
		stop_signal_aside_files() { grep -F -- "$1.vmsync-replaced-" "$WORK/s33-under" || true; }
		stop_signal_set_aside_under "$stamp"
	) </dev/null
}
s33_b="/r/vdb.qcow2.vmsync-replaced-1766900123"
check "every disk of the replica set aside under the stamp: none is named" "" "$(s33_under 1766900123 "$s33_a" "$s33_b")"
check "one that is still in place is" "/r/vdb.qcow2 " "$(s33_under 1766900123 "$s33_a")"
check "the first one too, and the second is looked at all the same" "/r/vda.qcow2 " "$(s33_under 1766900123 "$s33_b")"
check "nothing set aside: both" "/r/vda.qcow2 /r/vdb.qcow2 " "$(s33_under 1766900123)"
check "a delta file that went with a disk does not stand for that disk" "/r/vdb.qcow2 " \
	"$(s33_under 1766900123 "$s33_a" "${s33_a}_vmsync-cpt-1" "${s33_b}_vmsync-cpt-1")"
check "disks set aside under another stamp than the record names: both" "/r/vda.qcow2 /r/vdb.qcow2 " "$(s33_under 1766900124 "$s33_a" "$s33_b")"
check "a stamp that only begins like the one they carry is another" "/r/vda.qcow2 /r/vdb.qcow2 " "$(s33_under 176690012 "$s33_a" "$s33_b")"
check "and so is one that only ends like it" "/r/vda.qcow2 /r/vdb.qcow2 " "$(s33_under 766900123 "$s33_a" "$s33_b")"
check "a record that names no stamp: both, whatever lies there under no stamp" "/r/vda.qcow2 /r/vdb.qcow2 " \
	"$(s33_under "" "/r/vda.qcow2.vmsync-replaced-" "/r/vdb.qcow2.vmsync-replaced-")"
check "a disk whose name holds a space or a pattern character is taken as it is written: set aside it is not named, and a file its name would match as a pattern does not stand for it" \
	"|/r/v d[a]*.qcow2 " \
	"$( (target_disk_paths() { printf '/r/v d[a]*.qcow2\n'; }; stop_signal_aside_files() { printf '/r/v d[a]*.qcow2.vmsync-replaced-1766900123\n'; }; stop_signal_set_aside_under 1766900123) </dev/null)|$( (target_disk_paths() { printf '/r/v d[a]*.qcow2\n'; }; stop_signal_aside_files() { printf '/r/v daX.qcow2.vmsync-replaced-1766900123\n'; }; stop_signal_set_aside_under 1766900123) </dev/null)"
check "a replica whose disks cannot be read says so in their place, which is not nothing" \
	"every one: the disks of the replica could not be read from its definition" \
	"$( (target_disk_paths() { :; }; stop_signal_aside_files() { echo asked; }; stop_signal_set_aside_under 1766900123) </dev/null)"
check "a target that takes what is left of its input while it lists takes no disk off the list: all are read before it is asked" \
	"/r/vda.qcow2 /r/vdb.qcow2 " \
	"$( (target_disk_paths() { printf '/r/vda.qcow2\n/r/vdb.qcow2\n'; }; stop_signal_aside_files() { cat >/dev/null; }; stop_signal_set_aside_under 1766900123) </dev/null)"
check "a disk that is not set aside does not end the stage, under the bench's own shell options" "/r/vda.qcow2 /r/vdb.qcow2 |went on" \
	"$( (set -euo pipefail; target_disk_paths() { printf '/r/vda.qcow2\n/r/vdb.qcow2\n'; }; stop_signal_aside_files() { :; }; stop_signal_set_aside_under 1766900123; echo "|went on") </dev/null 2>&1)"
unset -f s33_under
unset s33_a s33_b
unset s33_r s33_noise s33_three
unset -f target_disk_paths

# THE WRITER OF 33g, with qemu-nbd played by a process that does nothing and
# names the socket in its command line, as qemu-nbd does. Everything else is
# what the target would run, on this machine, and what it says ends with the
# carriage return a remote shell's lines can end with.
#
# Each start and each end of the writer is made in a shell of its own, so that
# a version of these functions which bash refuses to go on with fails a check
# here and does not end the self-test.
#
# kill is noted there as it goes, and SENT ONLY TO THE PLAYED qemu-nbd, whose
# pid is in $s33_holder. A version of these functions that has lost one of its
# checks asks for other processes to be signalled: for the one a stale pid
# file names, or for all of them, which is what `kill -9 -1` means. The note
# is what shows that, and nothing is hurt by it.
eval "$(grep '^STOP_SIGNAL_HOLD_\(SOCK\|PID\)=' "$BENCH")"
check "the qemu-nbd of 33g has a socket and a pid file of its own on the target" \
	"/tmp/vmsync-bench-stop-signal-hold.sock /tmp/vmsync-bench-stop-signal-hold.pid" \
	"${STOP_SIGNAL_HOLD_SOCK:-} ${STOP_SIGNAL_HOLD_PID:-}"
STOP_SIGNAL_HOLD_SOCK="$WORK/s33-hold.sock"
STOP_SIGNAL_HOLD_PID="$WORK/s33-hold.pid"
s33_holdbin="$WORK/s33-holdbin"
s33_holdargs="$WORK/s33-holdargs"
s33_holdkills="$WORK/s33-holdkills"
mkdir -p "$s33_holdbin"
cat >"$s33_holdbin/qemu-nbd" <<EOF
#!/bin/bash
# qemu-nbd, played: it notes what it was started with, and leaves a process
# whose command line names the socket and whose pid is in the pid file. That
# process ends by itself once the directory of its socket is gone, which is
# the self-test's own: whatever becomes of the function that should end it,
# it does not outlive the self-test.
printf '%s\n' "\$*" >"$s33_holdargs"
[ "\${S33_NBD:-starts}" = starts ] || exit 1
while [ \$# -gt 0 ]; do
	case "\$1" in
	-k) sock="\$2" ;;
	--pid-file) pidfile="\$2" ;;
	esac
	shift
done
if [ "\${S33_NBD:-starts}\${S33_NBD_STUBBORN:-}" = startsyes ]; then
	bash -c 'trap "" TERM; while [ -d "\${1%/*}" ]; do sleep 0.2; done' s33-played-qemu-nbd "\$sock" >/dev/null 2>&1 &
else
	bash -c 'while [ -d "\${1%/*}" ]; do sleep 0.2; done' s33-played-qemu-nbd "\$sock" >/dev/null 2>&1 &
fi
echo \$! >"\$pidfile"
EOF
chmod +x "$s33_holdbin/qemu-nbd"
s33_holder=""
ssh_host_cmd() {
	shift
	PATH="$s33_holdbin:$PATH" S33_MAY_KILL="$s33_holder" sh -c "kill() { echo \"kill \$*\" >>'$s33_holdkills'; for s33_a in \"\$@\"; do [ -z \"\$S33_MAY_KILL\" ] || [ \"\$s33_a\" != \"\$S33_MAY_KILL\" ] || command kill \"\$@\"; done; }; ${S33_HOLD_SLEEP:-}$*" | sed 's/$/\r/'
}
# s33_gone PID -- whether that process is gone, a moment after it was ended
s33_gone() {
	local n=0
	while builtin kill -0 "$1" 2>/dev/null && [ "$n" -lt 20 ]; do
		sleep 0.1
		n=$((n + 1))
	done
	builtin kill -0 "$1" 2>/dev/null && echo there || echo gone
}
# s33_left -- which of the writer's two files are there
s33_left() { ls "$STOP_SIGNAL_HOLD_SOCK" "$STOP_SIGNAL_HOLD_PID" 2>/dev/null | sed 's|.*/s33-hold\.||' | tr '\n' ' ' | sed 's/ $//'; }
# s33_started -- the pid of the qemu-nbd that was just played, which is from
# now on the one process the target's kill is sent to
s33_started() { s33_holder="$(cat "$STOP_SIGNAL_HOLD_PID" 2>/dev/null)"; }
check "before it is started the writer is not there" "no" "$(stop_signal_hold_alive)"
(stop_signal_hold_begin /r/vdb.qcow2)
s33_started
: >"$STOP_SIGNAL_HOLD_SOCK"
check "it is started detached, on the image as qcow2 and for writing, with its socket and its pid file" \
	"--fork -f qcow2 -k $STOP_SIGNAL_HOLD_SOCK --pid-file $STOP_SIGNAL_HOLD_PID /r/vdb.qcow2" "$(cat "$s33_holdargs")"
check "once started it is there" "yes" "$(stop_signal_hold_alive)"
: >"$s33_holdkills"
(stop_signal_hold_end)
check "ending it asks it to stop first, and makes sure of it last" "kill $s33_holder|kill -9 $s33_holder" \
	"$(sed -n -e 1p -e '$p' "$s33_holdkills" | tr '\n' '|' | sed 's/|$//')"
check "then it is gone, and so are its socket and its pid file" "gone|no|" "$(s33_gone "$s33_holder")|$(stop_signal_hold_alive)|$(s33_left)"

# A writer an earlier run of the stage left behind is not this run's: its pid
# file must not be read as that of one that failed to start, and its socket
# must not be in the way of one that does.
(stop_signal_hold_begin /r/vda.qcow2)
s33_started
: >"$STOP_SIGNAL_HOLD_SOCK"
(S33_NBD=fails stop_signal_hold_begin /r/vdb.qcow2)
check "a writer that could not be started is not there, whatever an earlier one left: its files are removed first" "no|" \
	"$(stop_signal_hold_alive)|$(s33_left)"
builtin kill -KILL "$s33_holder" 2>/dev/null

# A pid file holds a number, and the number may be anybody's by now: here it
# is that of a process which has nothing to do with the stage. From here on
# the target's kill is sent to nobody.
s33_holder=""
sleep 300 &
s33_bystander=$!
echo "$s33_bystander" >"$STOP_SIGNAL_HOLD_PID"
: >"$s33_holdkills"
check "a pid file that names another process: the writer is not there" "no" "$(stop_signal_hold_alive)"
(stop_signal_hold_end)
check "ending it signals nothing, and removes the file" "|" "$(cat "$s33_holdkills")|$(s33_left)"
builtin kill -KILL "$s33_bystander" 2>/dev/null
wait "$s33_bystander" 2>/dev/null
for s33_bad in "" "-1" "self"; do
	printf '%s\n' "$s33_bad" >"$STOP_SIGNAL_HOLD_PID"
	: >"$s33_holdkills"
	s33_was="$(stop_signal_hold_alive)"
	(stop_signal_hold_end)
	check "a pid file that holds '$s33_bad': no writer is there, and nothing is signalled" "no|" "$s33_was|$(cat "$s33_holdkills")"
done

# A writer that does not end when asked is waited for, then ended for good.
# sleep is played on the target, so that the wait takes no time here.
(S33_NBD_STUBBORN=yes stop_signal_hold_begin /r/vdb.qcow2)
s33_started
: >"$s33_holdkills"
: >"$s33_slept"
(S33_HOLD_SLEEP="sleep() { echo \"\$1\" >>'$s33_slept'; }; " stop_signal_hold_end)
check "one that does not end when asked is waited for five times, a second each, and then killed" \
	"1 1 1 1 1|kill -9 $s33_holder|gone" \
	"$(tr '\n' ' ' <"$s33_slept" | sed 's/ $//')|$(tail -1 "$s33_holdkills")|$(s33_gone "$s33_holder")"
unset -f s33_gone s33_left s33_started
unset s33_holdbin s33_holdargs s33_holdkills s33_holder s33_bystander s33_bad s33_was s33_asked s33_slept STOP_SIGNAL_HOLD_SOCK STOP_SIGNAL_HOLD_PID

# WHAT THE STAGE READS OUT OF A LOG.
s33_two='2026/12/28 10:00:01 WARNING received stop signal number 2 while the cleanup is running: the cleanup goes on, and the run ends by itself when it is done. Stop signal number 5 forces an immediate exit that skips the rest of the cleanup signal=terminated'
s33_three="${s33_two/number 2 while/number 3 while}"
s33_cleaned='2026/12/28 10:00:02 WARNING cleanup complete, forcing process exit signal=terminated'
s33_forced='2026/12/28 10:00:01 ERROR received stop signal number 5: exiting NOW without finishing the cleanup. A guest may be left frozen signal=terminated'
# s33_clean LINE... -- what stop_signal_ended_clean answers for a log of those lines
s33_clean() {
	printf '%s\n' "$@" >"$s33_log"
	local rc=0
	stop_signal_ended_clean "$s33_log" || rc=$?
	echo "$rc"
}
check "a run told twice to stop that ends through its cleanup is one" 0 "$(s33_clean "$s33_two" "$s33_cleaned")"
check "one that was never told a second time is not" 1 "$(s33_clean "$s33_cleaned")"
check "nor one whose only repeated signal is another than the second" 1 "$(s33_clean "$s33_three" "$s33_cleaned")"
check "nor one that never says its cleanup is complete" 1 "$(s33_clean "$s33_two")"
check "nor one that says it is exiting without the rest of it" 1 "$(s33_clean "$s33_two" "$s33_forced" "$s33_cleaned")"
check "a log that is not there is not one" 1 \
	"$(rc=0; stop_signal_ended_clean "$WORK/s33-absent.log" || rc=$?; echo "$rc")"
unset -f s33_clean

# WAS THE RUN TOLD TO STOP BEFORE THE START OF ITS BACKUP JOB HAD ANSWERED: which
# of two things it says first.
eval "$(extract "$BENCH" stop_signal_before_start)"
s33_starts='2026/12/28 10:00:00 INFO starting incremental pull backup parent_checkpoint=vmsync-cpt-1 new_checkpoint=vmsync-cpt-2'
s33_told='2026/12/28 10:00:00 INFO received signal signal=terminated'
s33_exports='2026/12/28 10:00:00 INFO source nbd port in use side=source kind=nbd_export host=127.0.0.1 port=10809'
s33_relays='2026/12/28 10:00:00 INFO source nbd port in use side=source kind=bridge_remote host=127.0.0.1 port=10810'
# s33_early LINE... -- what stop_signal_before_start answers for a log of those lines
s33_early() {
	printf '%s\n' "$@" >"$s33_log"
	local rc=0
	stop_signal_before_start "$s33_log" || rc=$?
	echo "$rc"
}
check "a run told to stop before it says which port its backup job exports on was told before its start had answered" 0 \
	"$(s33_early "$s33_starts" "$s33_told" "$s33_exports")"
check "so was one that never came to say it" 0 "$(s33_early "$s33_starts" "$s33_told" "$s33_cleaned")"
check "one told to stop after it had said so was not" 1 "$(s33_early "$s33_starts" "$s33_exports" "$s33_told" "$s33_cleaned")"
check "a port it says for a relay is not the one its job exports on" 0 \
	"$(s33_early "$s33_starts" "$s33_relays" "$s33_told" "$s33_exports")"
check "the first signal is the one that counts, whatever is said after it" 0 \
	"$(s33_early "$s33_starts" "$s33_told" "$s33_exports" "$s33_told")"
check "and the first time it says the port, whatever it says again later" 1 \
	"$(s33_early "$s33_starts" "$s33_exports" "$s33_told" "$s33_exports")"
check "a run that was never told to stop was not" 1 "$(s33_early "$s33_starts" "$s33_exports")"
check "a repeated stop signal is not the one that started the cleanup" 1 "$(s33_early "$s33_starts" "$s33_two" "$s33_cleaned")"
check "a log that is not there says nothing" 1 \
	"$(rc=0; stop_signal_before_start "$WORK/s33-absent.log" || rc=$?; echo "$rc")"
check "a log with neither line does not end the stage, under the bench's own shell options" "went on:1" \
	"$(set -euo pipefail; echo "$s33_starts" >"$s33_log"; rc=0; stop_signal_before_start "$s33_log" || rc=$?; echo "went on:$rc")"
unset -f s33_early
unset s33_log s33_three s33_starts s33_told s33_exports s33_relays

# THE STAGE, with vmsync and the two watchers played. The watchers were driven
# above; here each notes what the stage started it with, and writes how many
# signals the played run of its phase was sent.
#
# What is played is set by variables, each defaulting to what a correct vmsync
# does on a guest that can be frozen:
#   S33_AGENT      yes | no             can the guest be frozen
#   S33_TWO        "RC SENT SAID LEFT"  the run told twice to stop with its
#                  backup job open: its exit, how many signals it was sent,
#                  what it says (clean | noline2 | nocomplete | forced |
#                  norule, a second signal logged without saying which one
#                  ends the run), and what stays on the source (nothing | job
#                  | checkpoint)
#   S33_FROZEN     "RC SENT SAID STATE LEFT"  the same with the guest frozen:
#                  STATE is what the guest's agent says after the run (thawed
#                  | frozen | none, when it does not answer)
#   S33_FIVE       "RC SAID"            the run told five times: fifth (it
#                  says the fifth ends it) | no4 (it says so without having
#                  logged the fourth) | goeson (it logs the fifth as one more)
#   S33_FIVE_AT    1 | 2 | 3 | never    the try in which the fifth signal
#                  reaches the run before it has ended
#   S33_AFTER5     incr | full | fail | job  the sync after it; job leaves a
#                  backup job on the source
#   S33_COPY       "RC HOW"             the run told to stop when its last
#                  disk is complete: kept (the replica keeps its checkpoint)
#                  | recorded (it names the one the cleanup removed)
#   S33_COPY_AT    1 | 2 | 3 | never    the try in which the cleanup removes
#                  the checkpoint; in the others the run completes
#   S33_LAST       known | none         can the replica's checkpoint be read
#   S33_AFTERCOPY  incr | full | fail   the sync after it
#   S33_START      "RC SENT SAID STATE LEFT"  the run told to stop before the
#                  start of its backup job had answered, with what S33_TWO and
#                  S33_FROZEN take
#   S33_START_AT   1 | 2 | 3 | never    the try in which the signals reach the
#                  run that early
#   S33_START_MISS stopped | completed  what becomes of a run they reach later:
#                  stopped once its job is there, or never reached at all
#   S33_START_SILENT_AT  the try in which the watcher writes nothing
#   S33_AFTERSTART incr | full | fail   the sync after it
#   S33_KILLED     recorded | other | norecord  what a run killed in its commit
#                  has left on the replica, beside a disk that is newer than the
#                  time on record for it: a record that names that disk, one
#                  that names another, or none
#   S33_KILLED_AT  1 | 2 | 3 | never    the try in which the kill leaves a disk
#                  that is newer; in the others no disk is
#   S33_DIRTY, S33_EXEC  yes | no       may the guest be asked to write, and
#                  does its agent run commands
#   S33_HOLD       yes | no | gone      the qemu-nbd of 33g: it starts and stays,
#                  it cannot be started, or it is gone when the sync has ended
#   S33_DURING     "RC SAID STATE"      the sync started while it holds the
#                  disk: its exit, what it says (down | quiet), and what the
#                  replica is after it (same | changed)
#   S33_REPAIR     incr | full | fail | silent | kept | left  the sync after
#                  that: fail does all that incr does and ends in failure,
#                  silent does not say that it finished that commit, kept
#                  leaves the record where it was, and left leaves a delta file
#   S33_VERIFY     incr | full | fail   the sync that compares every block
#   S33_GONE_KILLED, S33_GONE_AT        as S33_KILLED and S33_KILLED_AT, for
#                  the second run that is killed in its commit, the one of 33h
#   S33_GONE       "RC SAID STATE"      the sync after the delta files of that
#                  run were removed: its exit, what it says (refused | nogone:
#                  not that the file is gone | noadvice: not that a rebuild
#                  repairs it | quiet), and what the replica is after it (same
#                  | changed)
#   S33_REBUILD    ok | fail | silent | kept | left  the rebuild after it: fail
#                  does all that ok does and ends in failure, silent does not
#                  say that it removed delta files, kept leaves the record,
#                  and left leaves the file the stage planted
#   S33_GONE_VERIFY  incr | full | fail the sync that compares every block
#                  after that rebuild
#   S33_AFTER_GONE incr | fail          the sync made when 33h was not staged
#   S33_DISKS      two | none           can the disks of the replica be read
#   S33_ACTION     what the bench is set to do with a disk a rebuild replaces
#   S33_ASIDE      ok | fail | silent | left | copied | removed | kept | stamps
#                  | more  the rebuild of 33i: fail does all that ok does and
#                  ends in failure, silent does not say that it set delta
#                  files aside, left leaves the planted file beside the disk,
#                  copied sets it aside and leaves it there as well, removed
#                  removes it, kept sets it aside under the name it had with
#                  the stamp after it, stamps sets it aside under another
#                  stamp than its disk's, and more sets a second file aside
#   S33_AFTER_ASIDE  incr | full | fail the sync after that rebuild
#   S33_HOLD_KNOWN yes | no             does this vmsync know the two faults
#                  33j and 33k hold a rebuild with
#   S33_HELD       "RC SENT SAID LEFT CHAIN"  the rebuild told to stop while it is
#                  held before its record: its exit, how many signals it was
#                  sent, what it says (clean: the cleanup's last line | refused:
#                  its own refusal to mark | nocomplete: neither), what it
#                  leaves on the target (asis | marked: its record, with the
#                  disks in place | moved: a disk set aside and no record |
#                  written: a disk written to | forgot: the checkpoint the
#                  replica records is gone), and the source's chain (dropped |
#                  kept)
#   S33_CHAIN      some | none          does the source have a chain before it
#   S33_OTHER      no | yes             does the source carry another tool's
#                  checkpoint beside vmsync's
#   S33_FILES      read | unread        can the target's files be listed
#   S33_FOUND      clean | marked       the replica as 33j finds it: marked is
#                  one that carries a record of an unfinished copy already
#   S33_MARKED     "RC SENT HOW"        the rebuild told to stop once it has
#                  written its record: aside (every disk set aside under the
#                  stamp the record names) | inplace (none is) | one (the first
#                  only) | second (the second only) | otherstamp (under another
#                  stamp) | deltas (delta files under that stamp, no disk) |
#                  nostamp (a record that names none) | norecord
#   S33_REPAIRED   ok | fail | kept     the rebuild after them: kept ends well
#                  and leaves the record
#   S33_AFTER_STOP incr | full | fail   the sync after that rebuild
#   S33_AFTER      incr | full | fail   the sync after 33a and 33b
#   S33_KNOWN      yes | no             does this vmsync know the fault
#   S33_STATE, S33_TARGET, S33_BUSY, S33_BASELINE  what the stage finds
s33_stage() {
	fresh_csv
	RUN_DIR="$WORK/s33"
	rm -rf "$RUN_DIR"
	mkdir -p "$RUN_DIR/logs"
	local jobf="$RUN_DIR/job" cpsf="$RUN_DIR/cps" guestf="$RUN_DIR/guest" lastf="$RUN_DIR/last" watchf="$RUN_DIR/watchers" n=1 five=0 copy=0 starts=0 started=0
	local recf="$RUN_DIR/record" aheadf="$RUN_DIR/ahead" statef="$RUN_DIR/state" holdf="$RUN_DIR/hold" didf="$RUN_DIR/did" commits=0
	local deltaf="$RUN_DIR/deltas" gones=0 asidef="$RUN_DIR/aside" incf="$RUN_DIR/incomplete" filesf="$RUN_DIR/files"
	: >"$jobf"
	: >"$watchf"
	: >"$recf"
	: >"$aheadf"
	: >"$didf"
	: >"$deltaf"
	: >"$asidef"
	: >"$incf"
	printf '/r/vda.qcow2 9 9;/r/vdb.qcow2 9 9;' >"$filesf"
	REPLACED_DISK_ACTION="${S33_ACTION:-configured}"
	echo "vdb|vda=1,vdb=2|/r/vdb.qcow2 9 9;" >"$statef"
	echo "vmsync-cpt-1" >"$cpsf"
	echo thawed >"$guestf"
	if [ "${S33_LAST:-known}" = known ]; then echo "vmsync-cpt-1" >"$lastf"; else : >"$lastf"; fi
	dom_state() { echo "${S33_STATE:-running}"; }
	stage_needs_target_shutoff() { [ "${S33_TARGET:-off}" = off ]; }
	# virsh, played: the guest's agent answers from $guestf, a thaw the stage
	# asks for is noted, and anything else is the stage asking whether a
	# backup job is running already.
	virsh_uri() {
		case "$2" in
		qemu-agent-command) [ "$(cat "$guestf")" = none ] || printf '{"return":"%s"}\n' "$(cat "$guestf")" ;;
		domfsthaw)
			echo thawed >"$guestf"
			: >"$RUN_DIR/given-back"
			;;
		*) [ "${S33_BUSY:-no}" = yes ] ;;
		esac
	}
	source_job_export() { cat "$jobf"; }
	source_own_checkpoints() { cat "$cpsf"; }
	# The replica's records are the target domain's, and no other's.
	vmsync_meta_field() {
		case "$1 $2 $3" in
		"$TARGET_URI $TARGET_DOMAIN last_checkpoint") cat "$lastf" ;;
		"$TARGET_URI $TARGET_DOMAIN replica_committing") cat "$recf" ;;
		"$TARGET_URI $TARGET_DOMAIN replica_incomplete") cat "$incf" ;;
		esac
	}
	# The pair as 33j reads it before and after its rebuild, in the fields the
	# real one has: the record of an unfinished copy, the checkpoint and the
	# time the replica records, every disk with what is set aside for it, and
	# last the source's checkpoints.
	interrupted_reinit_state() {
		local cps files=""
		# Every checkpoint of the source, another tool's among them, as the
		# real one lists them. vmsync's own are what source_own_checkpoints
		# gives.
		cps="$(tr '\n' ' ' <"$cpsf")"
		[ "${S33_OTHER:-no}" = no ] || cps="${cps}other-tool-cp "
		[ "${S33_FILES:-read}" = unread ] || files="$(cat "$filesf")"
		printf '%s|%s|9|%s|%s' "$(cat "$incf")" "$(cat "$lastf")" "$files" "$cps"
	}
	# What 33f and 33g ask of the guest and of the target, played. Each notes
	# that it was asked, in order, in $didf.
	GUEST_DIRTY="${S33_DIRTY:-yes}"
	guest_exec_available() { [ "${S33_EXEC:-yes}" = yes ]; }
	guest_dirty() { echo dirty >>"$didf"; }
	stop_signal_commit_over() { echo over >>"$didf"; }
	stop_signal_disk_ahead() {
		echo ahead >>"$didf"
		cat "$aheadf"
	}
	disk_source_path() { [ "$1 $2" != "$TARGET_URI $TARGET_DOMAIN" ] || printf '/r/%s.qcow2' "$3"; }
	stop_signal_hold_begin() {
		echo "begin $1" >>"$didf"
		[ "${S33_HOLD:-yes}" = no ] || echo yes >"$holdf"
	}
	stop_signal_hold_alive() { cat "$holdf" 2>/dev/null || echo no; }
	stop_signal_hold_end() {
		echo end >>"$didf"
		rm -f "$holdf"
	}
	# The state of the replica holds its delta files, as the real one lists
	# them: a state read before they are removed is not the one read after.
	stop_signal_replica_state() {
		cat "$statef"
		cat "$deltaf"
	}
	# The delta files beside the replica's disks, as $deltaf has them.
	stop_signal_delta_files() { cat "$deltaf"; }
	stop_signal_remove_delta_files() {
		echo removed >>"$didf"
		: >"$deltaf"
	}
	stop_signal_plant_delta_file() {
		echo "plant $1" >>"$didf"
		printf '%s_vmsync-cpt-bench-planted' "$1" >"$deltaf"
	}
	# The disks of the replica, in the order of its definition, and what is
	# set aside for them on the target, as $asidef has it.
	target_disk_paths() { [ "${S33_DISKS:-two}" = none ] || printf '/r/vda.qcow2\n/r/vdb.qcow2\n'; }
	stop_signal_aside_files() { grep -F -- "$1.vmsync-replaced-" "$asidef" || true; }
	sweep_replaced_disks() {
		echo swept >>"$didf"
		: >"$asidef"
	}
	bench_sync_ok() { [ "$RUN_RC" = 0 ]; }
	bench_sync_hint() { :; }
	log_reason() { :; }
	# A check, and beside one that failed what the stage says of it, for the
	# checks that ask.
	fo_check() {
		printf '%s=%s\n' "$2" "$3"
		[ "$3" = 0 ] || printf '%s\t%s\n' "$2" "${4:-}" >>"$RUN_DIR/failed"
	}
	# A row that is not graded, and beside it why, for the checks that ask.
	ungraded_row() {
		printf '%s=%s\n' "$2" "$3"
		printf '%s\t%s\n' "$2" "${4:-}" >>"$RUN_DIR/reasons"
	}
	# The watchers, played: each notes what the stage started it with.
	stop_signal_send() {
		local phase="${1##*/stop-signal.}" rc sent rest
		phase="${phase%.log}"
		printf 'watch %s: %s | %s | %s | %s | %s\n' "$phase" "${1#"$RUN_DIR"/}" "$2" "${3#"$RUN_DIR"/}" "$4" "${5#"$RUN_DIR"/}" >>"$watchf"
		case "$phase" in
		two-signals) read -r rc sent rest <<<"${S33_TWO:-1 2 clean nothing}" ;;
		frozen) read -r rc sent rest <<<"${S33_FROZEN:-1 2 clean thawed nothing}" ;;
		start)
			read -r rc sent rest <<<"${S33_START:-1 2 clean thawed nothing}"
			echo watched >>"$RUN_DIR/start-watches"
			[ "${S33_START_SILENT_AT:-0}" != "$(wc -l <"$RUN_DIR/start-watches")" ] || sent=none
			;;
		rebuild-held) read -r rc sent rest <<<"${S33_HELD:-1 1 clean asis dropped}" ;;
		rebuild-marked) read -r rc sent rest <<<"${S33_MARKED:-1 1 aside}" ;;
		*) sent="$4" ;;
		esac
		# none: a watcher that never found its run's line, and wrote nothing.
		[ "$sent" = none ] || printf 'sent=%s\n' "$sent" >"$5"
	}
	stop_signal_after_copy() {
		printf 'watch after-copy: %s | %s | %s\n' "${1#"$RUN_DIR"/}" "${2#"$RUN_DIR"/}" "${3#"$RUN_DIR"/}" >>"$watchf"
		printf 'sent=1\n' >"$3"
	}
	stop_signal_kill_at_commit() {
		local phase="${1##*/stop-signal.}"
		printf 'watch %s: %s | %s\n' "${phase%.log}" "${1#"$RUN_DIR"/}" "${2#"$RUN_DIR"/}" >>"$watchf"
	}
	# watched -- a played run that is watched lasts until its watcher has
	# noted what it was started with: the stage ends the watcher the moment
	# the run is over.
	watched() {
		local waited=0
		started=$((started + 1))
		until [ "$(wc -l <"$watchf")" -ge "$started" ] || [ "$waited" -ge 150 ]; do
			sleep 0.02
			waited=$((waited + 1))
		done
		# and a moment more, for what it writes after that note
		sleep 0.05
	}
	# said LINE -- one line of the played run's log
	said() { printf '2026/12/28 10:00:00 %s\n' "$1" >>"$RUN_LOG"; }
	fault() { said "WARNING TEST FAULT $1"; }
	again() { said "WARNING received stop signal number $1 while the cleanup is running: the cleanup goes on, and the run ends by itself when it is done. Stop signal number 5 forces an immediate exit that skips the rest of the cleanup signal=terminated"; }
	cleaned() { said "WARNING cleanup complete, forcing process exit signal=terminated"; }
	forced() { said "ERROR received stop signal number 5: exiting NOW without finishing the cleanup. A guest may be left frozen, a source VM paused, a backup job open on the source or an export running on the target; check them by hand signal=terminated"; }
	# told HOW -- what a run says from its first stop signal on
	told() {
		said "INFO received signal signal=terminated"
		case "$1" in
		clean)
			again 2
			cleaned
			;;
		noline2) cleaned ;;
		nocomplete) again 2 ;;
		forced)
			again 2
			forced
			;;
		norule)
			said "WARNING received stop signal number 2 while the cleanup is running: the cleanup goes on signal=terminated"
			cleaned
			;;
		esac
	}
	# leaves WHAT -- what a run leaves on the source
	leaves() {
		[ "$1" != job ] || echo "vmsync-$(uname -n)-vmsync-cpt-9-vda" >"$jobf"
		[ "$1" != checkpoint ] || echo "vmsync-cpt-9" >>"$cpsf"
	}
	# next HOW -- an ordinary sync: incr | full | fail. One that completes
	# makes a checkpoint, which is the only one left on the source and the one
	# the replica names from then on.
	next() {
		case "$1" in
		incr) said "INFO starting incremental pull backup" ;;
		full) said "INFO starting full pull backup (no incremental bitmap)" ;;
		fail)
			said "INFO starting incremental pull backup"
			RUN_RC=1
			return 0
			;;
		esac
		n=$((n + 1))
		echo "vmsync-cpt-$n" >"$cpsf"
		[ "${S33_LAST:-known}" != known ] || echo "vmsync-cpt-$n" >"$lastf"
	}
	bench_sync() {
		local phase="$2" rc sent how state left chain stamp
		printf 'ran %s: %s\n' "$phase" "${*:3}"
		RUN_LOG="$RUN_DIR/logs/$1.$phase.log"
		# A log an earlier try left is what a watcher would take for this run's.
		[ ! -e "$RUN_LOG" ] || printf 'stale %s\n' "$phase"
		: >"$RUN_LOG"
		RUN_RC=0
		case "$phase" in
		two-signals | frozen | five-signals | after-copy | start | commit-killed | delta-gone-killed | rebuild-held | rebuild-marked) watched ;;
		esac
		case "$phase" in
		baseline)
			RUN_RC="${S33_BASELINE:-0}"
			said "INFO starting incremental pull backup"
			;;
		two-signals)
			if [ "${S33_KNOWN:-yes}" = no ]; then
				said 'ERROR invalid -test error=unknown -test fault "stall-after-backup-start"'
				RUN_RC=2
				return 0
			fi
			read -r rc sent how left <<<"${S33_TWO:-1 2 clean nothing}"
			fault "stall-after-backup-start: the backup job has started and the guest is thawed."
			told "$how"
			leaves "$left"
			RUN_RC="$rc"
			;;
		frozen)
			if [ "${S33_AGENT:-yes}" = no ]; then
				said "ERROR sync failed error=-test=slow-backup-start needs a guest that could be frozen: the limit it outwaits protects a frozen guest"
				RUN_RC=1
				return 0
			fi
			read -r rc sent how state left <<<"${S33_FROZEN:-1 2 clean thawed nothing}"
			fault "slow-backup-start: libvirt has started the backup job and made its checkpoint"
			told "$how"
			echo "$state" >"$guestf"
			leaves "$left"
			RUN_RC="$rc"
			;;
		five-signals)
			five=$((five + 1))
			read -r rc how <<<"${S33_FIVE:-1 fifth}"
			fault "stall-after-backup-start: the backup job has started and the guest is thawed."
			said "INFO received signal signal=terminated"
			again 2
			if [ "${S33_FIVE_AT:-1}" = "$five" ]; then
				again 3
				case "$how" in
				fifth)
					again 4
					forced
					;;
				no4) forced ;;
				goeson)
					again 4
					again 5
					;;
				esac
				# Ended without its cleanup, it leaves its job and its checkpoint.
				leaves job
				leaves checkpoint
			else
				cleaned
			fi
			RUN_RC="$rc"
			;;
		after-five-signals)
			: >"$jobf"
			sed -i '/^vmsync-cpt-9$/d' "$cpsf"
			case "${S33_AFTER5:-incr}" in
			job)
				next incr
				leaves job
				;;
			*) next "${S33_AFTER5:-incr}" ;;
			esac
			;;
		after-copy)
			copy=$((copy + 1))
			read -r rc how <<<"${S33_COPY:-1 kept}"
			said "INFO reading disk via libvirt backup NBD tcp export disk=vda export=x"
			said "INFO disk sync complete disk=vda elapsed=1.1s"
			said "INFO received signal signal=terminated"
			if [ "${S33_COPY_AT:-1}" = "$copy" ]; then
				said "INFO removed checkpoint trigger=terminated checkpoint=vmsync-cpt-gone"
				[ "$how" != recorded ] || echo "vmsync-cpt-gone" >"$lastf"
				RUN_RC="$rc"
			else
				# The signal came after the run had kept its checkpoint: it
				# completes, and the replica names the new one.
				n=$((n + 1))
				echo "vmsync-cpt-$n" >"$cpsf"
				[ "${S33_LAST:-known}" != known ] || echo "vmsync-cpt-$n" >"$lastf"
				cleaned
			fi
			;;
		after-after-copy) next "${S33_AFTERCOPY:-incr}" ;;
		start)
			starts=$((starts + 1))
			read -r rc sent how state left <<<"${S33_START:-1 2 clean thawed nothing}"
			said "INFO starting incremental pull backup parent_checkpoint=vmsync-cpt-$n new_checkpoint=vmsync-cpt-9"
			if [ "${S33_START_AT:-1}" = "$starts" ]; then
				# Told to stop before the start of its backup job had answered.
				told "$how"
				echo "$state" >"$guestf"
				leaves "$left"
				RUN_RC="$rc"
			elif [ "${S33_START_MISS:-stopped}" = completed ]; then
				# The signals never reached it, and it completed.
				said "INFO source nbd port in use side=source kind=nbd_export host=127.0.0.1 port=10809"
				next incr
			else
				# Told to stop once its job was there: the cleanup found it.
				said "INFO source nbd port in use side=source kind=nbd_export host=127.0.0.1 port=10809"
				told clean
				RUN_RC=1
			fi
			;;
		after-start)
			: >"$jobf"
			sed -i '/^vmsync-cpt-9$/d' "$cpsf"
			next "${S33_AFTERSTART:-incr}"
			;;
		commit-killed)
			commits=$((commits + 1))
			echo ran >>"$didf"
			said "INFO Committing changes to base image=/r/vdb.qcow2 disk=vdb"
			RUN_RC=137
			if [ "${S33_KILLED_AT:-1}" = "$commits" ]; then
				# Killed while its commit wrote: that disk is ahead of the time
				# on record for it, and its delta file is beside it.
				echo vdb >"$aheadf"
				printf '/r/vdb.qcow2_vmsync-cpt-1' >"$deltaf"
				case "${S33_KILLED:-recorded}" in
				recorded) echo vda,vdb >"$recf" ;;
				other) echo vda >"$recf" ;;
				esac
			fi
			;;
		commit-running)
			read -r rc how state <<<"${S33_DURING:-75 down same}"
			[ "$how" != down ] || said "WARNING standing down and leaving the replica as it is: a previous run's commit is still writing it vm=s33-tgt"
			[ "$state" != changed ] || echo "vdb|vda=1,vdb=3|/r/vdb.qcow2 9 9;" >"$statef"
			[ "${S33_HOLD:-yes}" != gone ] || echo no >"$holdf"
			RUN_RC="$rc"
			;;
		after-commit-killed)
			# The disk that was ahead is one the finish stamps, and the kill of
			# 33h has to put a disk ahead by itself.
			: >"$aheadf"
			case "${S33_REPAIR:-incr}" in
			fail)
				# It says and does all a sync that finishes does, and fails
				# after that.
				said "INFO the commit that a previous run left unfinished is finished: these disks are whole again, at that run's point in time disks=vda,vdb"
				next fail
				: >"$recf"
				: >"$deltaf"
				;;
			silent)
				next incr
				: >"$recf"
				: >"$deltaf"
				;;
			kept)
				said "INFO the commit that a previous run left unfinished is finished: these disks are whole again, at that run's point in time disks=vda,vdb"
				next incr
				: >"$deltaf"
				;;
			left)
				said "INFO the commit that a previous run left unfinished is finished: these disks are whole again, at that run's point in time disks=vda,vdb"
				next incr
				: >"$recf"
				;;
			*)
				said "INFO the commit that a previous run left unfinished is finished: these disks are whole again, at that run's point in time disks=vda,vdb"
				next "${S33_REPAIR:-incr}"
				: >"$recf"
				: >"$deltaf"
				;;
			esac
			;;
		verified-commit-killed) next "${S33_VERIFY:-incr}" ;;
		delta-gone-killed)
			gones=$((gones + 1))
			echo ran >>"$didf"
			said "INFO Committing changes to base image=/r/vdb.qcow2 disk=vdb"
			RUN_RC=137
			if [ "${S33_GONE_AT:-1}" = "$gones" ]; then
				echo vdb >"$aheadf"
				printf '/r/vdb.qcow2_vmsync-cpt-2' >"$deltaf"
				case "${S33_GONE_KILLED:-recorded}" in
				recorded) echo vda,vdb >"$recf" ;;
				other) echo vda >"$recf" ;;
				esac
			fi
			;;
		delta-gone)
			echo "sync $phase" >>"$didf"
			read -r rc how state <<<"${S33_GONE:-1 refused same}"
			case "$how" in
			refused) said "ERROR sync failed error=a previous run started committing into vdb (/r/vdb.qcow2) and did not record that the commit ended, and the delta file that would finish it is gone (/r/vdb.qcow2_vmsync-cpt-2). The disks that record names may hold a mix of two points in time, and nothing on the target can complete them: rebuild this replica with -reinit (-reinit-after-failures does that on its own if it is set)" ;;
			nogone) said "ERROR sync failed error=a previous run started committing into vdb. Nothing on the target can complete them: rebuild this replica with -reinit" ;;
			noadvice) said "ERROR sync failed error=a previous run started committing into vdb (/r/vdb.qcow2), and the delta file that would finish it is gone (/r/vdb.qcow2_vmsync-cpt-2)." ;;
			esac
			[ "$state" != changed ] || echo "vdb|vda=1,vdb=3|/r/vdb.qcow2 9 9;" >"$statef"
			RUN_RC="$rc"
			;;
		rebuilt-delta-gone)
			echo "sync $phase $REPLACED_DISK_ACTION" >>"$didf"
			# What a rebuild says before it copies: of the delta files beside
			# a disk, then of the disk. It says the second of every disk it
			# replaces, whatever it did and said of the files beside it, so
			# that line is in the log of the rebuild that is silent too.
			[ "${S33_REBUILD:-ok}" = silent ] || said "INFO reinit: removed the delta files an earlier run left beside this target disk path=/r/vdb.qcow2"
			said "INFO reinit: removing target disk path=/r/vdb.qcow2"
			# And what it leaves on the target.
			case "${S33_REBUILD:-ok}" in
			fail)
				: >"$recf"
				: >"$deltaf"
				RUN_RC=1
				;;
			kept)
				next full
				: >"$deltaf"
				;;
			left)
				next full
				: >"$recf"
				;;
			*)
				next full
				: >"$recf"
				: >"$deltaf"
				;;
			esac
			;;
		verified-delta-gone) next "${S33_GONE_VERIFY:-incr}" ;;
		after-delta-gone-killed)
			next "${S33_AFTER_GONE:-incr}"
			: >"$recf"
			: >"$deltaf"
			;;
		rebuilt-aside)
			# The disk of the replica that comes first is set aside under one
			# stamp, and the file planted beside it under that name.
			echo "sync $phase $REPLACED_DISK_ACTION" >>"$didf"
			local a="/r/vda.qcow2.vmsync-replaced-1766900123"
			# What a rebuild says before it copies: of the delta files beside
			# a disk, then of the disk. It says the second of every disk it
			# sets aside, whatever it did and said of the files beside it, so
			# that line is in the log of the rebuild that is silent too.
			case "${S33_ASIDE:-ok}" in
			silent) ;;
			removed) said "INFO reinit: removed the delta files an earlier run left beside this target disk path=/r/vda.qcow2" ;;
			*) said "WARNING reinit: set aside the delta files an earlier run left beside this target disk, under the name that disk is set aside with path=/r/vda.qcow2" ;;
			esac
			said "WARNING reinit: renaming target disk aside instead of deleting it path=/r/vda.qcow2 renamed_to=$a"
			# And what it leaves on the target.
			case "${S33_ASIDE:-ok}" in
			fail)
				: >"$deltaf"
				printf '%s\n%s_vmsync-cpt-bench-planted\n' "$a" "$a" >"$asidef"
				RUN_RC=1
				;;
			left)
				next full
				printf '%s\n' "$a" >"$asidef"
				;;
			copied)
				next full
				printf '%s\n%s_vmsync-cpt-bench-planted\n' "$a" "$a" >"$asidef"
				;;
			removed)
				next full
				: >"$deltaf"
				printf '%s\n' "$a" >"$asidef"
				;;
			kept)
				next full
				printf '/r/vda.qcow2_vmsync-cpt-bench-planted.vmsync-replaced-1766900123' >"$deltaf"
				printf '%s\n' "$a" >"$asidef"
				;;
			stamps)
				next full
				: >"$deltaf"
				printf '%s\n/r/vda.qcow2.vmsync-replaced-1766900124_vmsync-cpt-bench-planted\n' "$a" >"$asidef"
				;;
			more)
				next full
				: >"$deltaf"
				printf '%s\n%s_vmsync-cpt-bench-planted\n%s_vmsync-cpt-other\n' "$a" "$a" "$a" >"$asidef"
				;;
			*)
				next full
				: >"$deltaf"
				printf '%s\n%s_vmsync-cpt-bench-planted\n' "$a" "$a" >"$asidef"
				;;
			esac
			;;
		after-aside)
			next "${S33_AFTER_ASIDE:-incr}"
			# The pair as 33j finds it, which is what this sync left: the
			# replica marked or not, the source with a chain or without, and
			# in the file the watchers write what the last of them wrote.
			[ "${S33_FOUND:-clean}" = clean ] || echo "verb=reinit,at=1766900100,action=a0,host=s33,aside=1766900100" >"$incf"
			[ "${S33_CHAIN:-some}" = some ] || : >"$cpsf"
			printf 'sent=1\n' >"$RUN_DIR/stop-signal.sent"
			;;
		rebuild-held)
			echo "sync $phase $REPLACED_DISK_ACTION" >>"$didf"
			if [ "${S33_HOLD_KNOWN:-yes}" = no ]; then
				said 'ERROR invalid -test error=unknown -test fault "stall-after-chain-drop"'
				RUN_RC=2
				return 0
			fi
			read -r rc sent how left chain <<<"${S33_HELD:-1 1 clean asis dropped}"
			said "WARNING reinit requested: discarding checkpoint chain and existing target state domain=s33"
			fault "stall-after-chain-drop: the source's checkpoint chain is dropped and nothing of the replica has been touched. Holding the rebuild still until this run is sent a stop signal"
			said "INFO received signal signal=terminated"
			# How it says that the signal ended it: the cleanup's last line,
			# or its own refusal when the rebuild is over before the cleanup.
			case "$how" in
			clean) cleaned ;;
			refused) said "ERROR sync failed error=stopped by a signal before the copy could be recorded: this rebuild was told to stop before it marked the replica, so nothing on the target has been deleted, renamed or undefined and the replica is exactly as it was." ;;
			esac
			# What it leaves on the target, and of the source's chain.
			case "$left" in
			forgot) : >"$lastf" ;;
			marked) echo "verb=reinit,at=1766900200,action=a1,host=s33,aside=1766900200" >"$incf" ;;
			moved) printf '/r/vda.qcow2.vmsync-replaced-1766900200 9 9;/r/vdb.qcow2 9 9;' >"$filesf" ;;
			written) printf '/r/vda.qcow2 9 10;/r/vdb.qcow2 9 9;' >"$filesf" ;;
			esac
			[ "$chain" = kept ] || : >"$cpsf"
			RUN_RC="$rc"
			;;
		rebuild-marked)
			echo "sync $phase $REPLACED_DISK_ACTION" >>"$didf"
			if [ "${S33_HOLD_KNOWN:-yes}" = no ]; then
				said 'ERROR invalid -test error=unknown -test fault "stall-after-record"'
				RUN_RC=2
				return 0
			fi
			read -r rc sent how <<<"${S33_MARKED:-1 1 aside}"
			stamp=1766900300
			said "WARNING reinit requested: discarding checkpoint chain and existing target state domain=s33"
			# A rebuild keeps a record that is there, and says so in place of
			# the line that it wrote one.
			if [ -s "$incf" ]; then
				said "WARNING this replica already carries an interrupted-copy record; keeping it rather than replacing it. It is the record of the first copy that did not end, and what this run sets aside or removes is whatever that copy left under the disks' names vm=s33-tgt"
			else
				said "INFO recorded on the target that a full copy is starting, so an interrupted one cannot be promoted as a healthy replica vm=s33-tgt replica_incomplete=verb=reinit,at=$stamp,action=a2,host=s33,aside=$stamp"
				case "$how" in
				nostamp) echo "verb=reinit,at=$stamp,action=a2,host=s33" >"$incf" ;;
				norecord) ;;
				*) echo "verb=reinit,at=$stamp,action=a2,host=s33,aside=$stamp" >"$incf" ;;
				esac
			fi
			# Held past its record, whether it wrote one or kept the one that
			# was there, and told to stop while it is held.
			fault "stall-after-record: this rebuild is past its record on the replica and has moved no disk. Holding it still"
			said "INFO received signal signal=terminated"
			# What is set aside on the target when it has ended.
			case "$how" in
			aside) printf '/r/vda.qcow2.vmsync-replaced-%s\n/r/vdb.qcow2.vmsync-replaced-%s\n' "$stamp" "$stamp" >"$asidef" ;;
			one) printf '/r/vda.qcow2.vmsync-replaced-%s\n' "$stamp" >"$asidef" ;;
			second) printf '/r/vdb.qcow2.vmsync-replaced-%s\n' "$stamp" >"$asidef" ;;
			otherstamp) printf '/r/vda.qcow2.vmsync-replaced-1766900301\n/r/vdb.qcow2.vmsync-replaced-1766900301\n' >"$asidef" ;;
			deltas) printf '/r/vda.qcow2.vmsync-replaced-%s_vmsync-cpt-1\n/r/vdb.qcow2.vmsync-replaced-%s_vmsync-cpt-1\n' "$stamp" "$stamp" >"$asidef" ;;
			*) : >"$asidef" ;;
			esac
			cleaned
			RUN_RC="$rc"
			;;
		rebuilt-after-stop)
			echo "sync $phase $REPLACED_DISK_ACTION" >>"$didf"
			case "${S33_REPAIRED:-ok}" in
			fail)
				: >"$incf"
				RUN_RC=1
				;;
			kept) next full ;;
			*)
				next full
				: >"$incf"
				;;
			esac
			;;
		after-rebuilt-after-stop) next "${S33_AFTER_STOP:-incr}" ;;
		rebuilt-after-commit-killed) next full ;;
		after-*)
			: >"$jobf"
			sed -i '/^vmsync-cpt-9$/d' "$cpsf"
			next "${S33_AFTER:-incr}"
			;;
		esac
	}
	stage_stop_signal
	# What the bench is set to do with a replaced disk, once the stage is over.
	printf '%s' "$REPLACED_DISK_ACTION" >"$RUN_DIR/knob"
	awk -F, 'NR>1 && ($2 == "precondition" || $2 == "dryrun") { print $2 "=" $9 }' "$CSV"
	sed 's/^/started /' "$watchf"
	sed 's/^/did /' "$didf"
}
# s33_said LABEL -- what one check of the stage was given: 0, 1, or N/A.
s33_said() { s33_stage | sed -n "s/^$1=//p"; }
# s33_rows -- every check of the stage, in order
s33_rows() { s33_stage | grep -v -e '^ran ' -e '^started ' -e '^stale ' -e '^did ' | sed 's/^.*=//' | tr '\n' ' ' | sed 's/ $//'; }
# s33_runs -- the syncs the stage made, in order
s33_runs() { s33_stage | grep '^ran ' | tr '\n' '|' | sed 's/|$//'; }
TAMPER_DISK_DEV=vda
SOURCE_URI=qemu:///system
TARGET_URI=qemu+ssh://root@target/system
SOURCE_DOMAIN=s33
TARGET_DOMAIN=s33-tgt
TARGET_HOST=target
CONF=/etc/bench.conf

# The run that is killed in its commit is tried a counted number of times. A
# loop that did not count would never end where no try lands, and every check
# below that plays such a stage would wait for it: so the count is read here,
# before any of them runs.
check "each try at a run killed in its commit is counted, and there are three at the most" "1 1" \
	"$(extract "$BENCH" stop_signal_killed_in_commit | grep -c '^		try=\$((try + 1))$') $(extract "$BENCH" stop_signal_killed_in_commit | grep -c '^	while \[ "\$try" -lt 3 \]; do$')"
check "a correct vmsync on a guest that freezes passes every check" "0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0" "$(s33_rows)"
check "with one run under each hold and three that are not held, each followed by an ordinary sync, the runs that are killed with the syncs and rebuilds after them, and last the two rebuilds that are told to stop, the one that repairs after them and its sync" \
	"ran baseline: |ran two-signals: -test=stall-after-backup-start|ran after-two-signals: -verify=fast|ran frozen: -test=slow-backup-start|ran after-frozen: -verify=fast|ran five-signals: -test=stall-after-backup-start|ran after-five-signals: -verify=fast|ran after-copy: |ran after-after-copy: -verify=fast|ran start: |ran after-start: -verify=fast|ran commit-killed: |ran commit-running: |ran after-commit-killed: |ran verified-commit-killed: -verify=full|ran delta-gone-killed: |ran delta-gone: |ran rebuilt-delta-gone: -reinit|ran verified-delta-gone: -verify=full|ran rebuilt-aside: -reinit|ran after-aside: -verify=fast|ran rebuild-held: -reinit -test=stall-after-chain-drop|ran rebuild-marked: -reinit -test=stall-after-record|ran rebuilt-after-stop: -reinit|ran after-rebuilt-after-stop: -verify=fast" \
	"$(s33_runs)"
check "each watcher reads the log and names the metrics file of the run it is for" \
	"started watch two-signals: logs/stop-signal.two-signals.log | TEST FAULT stall-after-backup-start | prom/stop-signal.two-signals.prom | 2 | stop-signal.sent|started watch frozen: logs/stop-signal.frozen.log | TEST FAULT slow-backup-start | prom/stop-signal.frozen.prom | 2 | stop-signal.sent|started watch five-signals: logs/stop-signal.five-signals.log | TEST FAULT stall-after-backup-start | prom/stop-signal.five-signals.prom | 5 | stop-signal.sent|started watch after-copy: logs/stop-signal.after-copy.log | prom/stop-signal.after-copy.prom | stop-signal.sent|started watch start: logs/stop-signal.start.log | starting [a-z]* pull backup | prom/stop-signal.start.prom | 2 | stop-signal.sent|started watch commit-killed: logs/stop-signal.commit-killed.log | prom/stop-signal.commit-killed.prom|started watch delta-gone-killed: logs/stop-signal.delta-gone-killed.log | prom/stop-signal.delta-gone-killed.prom|started watch rebuild-held: logs/stop-signal.rebuild-held.log | TEST FAULT stall-after-chain-drop | prom/stop-signal.rebuild-held.prom | 1 | stop-signal.sent|started watch rebuild-marked: logs/stop-signal.rebuild-marked.log | TEST FAULT stall-after-record | prom/stop-signal.rebuild-marked.prom | 1 | stop-signal.sent" \
	"$(s33_stage | grep '^started ' | tr '\n' '|' | sed 's/|$//')"
check "those are the names a run of the bench gives its log and its metrics file" 2 \
	"$(extract "$BENCH" run_vmsync | grep -c -e '^        local prom_file="\$RUN_DIR/prom/\${scenario}.\${phase}.prom"$' -e '^        local log_file="\$RUN_DIR/logs/\${scenario}.\${phase}.log"$')"
check "a guest with no agent: the frozen run is not graded and nothing is synced after it, the rest passes" \
	"0 0 0 0 N/A 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0|ran frozen: -test=slow-backup-start|ran five-signals: -test=stall-after-backup-start" \
	"$(S33_AGENT=no s33_rows)|$(S33_AGENT=no s33_stage | grep '^ran ' | sed -n '/^ran frozen/,/^ran five-signals/p' | tr '\n' '|' | sed 's/|$//')"

s33_ends="two-signals: a run told twice to stop ends through its cleanup"
check "33a: a run that never logs its second signal fails" 1 "$(S33_TWO="1 2 noline2 nothing" s33_said "$s33_ends")"
check "33a: one that never says its cleanup is complete fails" 1 "$(S33_TWO="1 2 nocomplete nothing" s33_said "$s33_ends")"
check "33a: one that says it is exiting without it fails" 1 "$(S33_TWO="1 2 forced nothing" s33_said "$s33_ends")"
check "33a: one that ends in success fails" 1 "$(S33_TWO="0 2 clean nothing" s33_said "$s33_ends")"
check "33a: one that was sent a single signal fails" 1 "$(S33_TWO="1 1 clean nothing" s33_said "$s33_ends")"
check "33a: one that was sent none fails" 1 "$(S33_TWO="1 0 clean nothing" s33_said "$s33_ends")"
s33_which="two-signals: the run says which stop signal would end it"
check "33a: a second signal logged without saying which one ends the run fails that check, and no other" "0 1 0 0" \
	"$(S33_TWO="1 2 norule nothing" s33_rows | cut -d' ' -f1-4)"
check "33a: a job left on the source fails" 1 "$(S33_TWO="1 2 clean job" s33_said "two-signals: no backup job and no checkpoint of that run are left on the source")"
check "33a: a checkpoint left on the source fails" 1 "$(S33_TWO="1 2 clean checkpoint" s33_said "two-signals: no backup job and no checkpoint of that run are left on the source")"
check "33a: a next sync that copies in full fails" 1 "$(S33_AFTER=full s33_said "two-signals: the next sync is incremental and verifies")"
check "33a: a next sync that fails fails" 1 "$(S33_AFTER=fail s33_said "two-signals: the next sync is incremental and verifies")"
check "33a: a vmsync that does not know the fault fails once and the stage stops" \
	"ran baseline: |ran two-signals: -test=stall-after-backup-start|a run can be held still with its backup job open=1" \
	"$(S33_KNOWN=no s33_stage | grep -v -e '^started ' -e '^stale ' | tr '\n' '|' | sed 's/|$//')"
unset s33_ends s33_which

s33_thawed="frozen: a guest frozen when its run is told twice to stop is thawed"
# s33_freezing -- what that check was given, and whether the stage thawed the guest itself
s33_freezing() {
	printf '%s|%s' "$(s33_said "$s33_thawed")" "$([ -e "$WORK/s33/given-back" ] && echo thawed-by-the-stage)"
}
check "33b: a guest that is thawed passes, and the stage does not thaw it" "0|" "$(s33_freezing)"
check "33b: a guest left frozen fails, and the stage thaws it" "1|thawed-by-the-stage" "$(S33_FROZEN="1 2 clean frozen nothing" s33_freezing)"
check "33b: a guest whose agent no longer answers fails, and is not thawed by the stage on a guess" "1|" \
	"$(S33_FROZEN="1 2 clean none nothing" s33_freezing)"
check "33b: a run that never logs its second signal fails" "1|" "$(S33_FROZEN="1 2 noline2 thawed nothing" s33_freezing)"
check "33b: one that never says its cleanup is complete fails" "1|" "$(S33_FROZEN="1 2 nocomplete thawed nothing" s33_freezing)"
check "33b: one that says it is exiting without it fails" "1|" "$(S33_FROZEN="1 2 forced thawed nothing" s33_freezing)"
check "33b: one that was sent a single signal fails" "1|" "$(S33_FROZEN="1 1 clean thawed nothing" s33_freezing)"
check "33b: a job left on the source fails" 1 "$(S33_FROZEN="1 2 clean thawed job" s33_said "frozen: no backup job and no checkpoint of that run are left on the source")"
check "33b: a checkpoint left on the source fails" 1 "$(S33_FROZEN="1 2 clean thawed checkpoint" s33_said "frozen: no backup job and no checkpoint of that run are left on the source")"
check "33b: a next sync that copies in full fails" 1 "$(S33_AFTER=full s33_said "frozen: the next sync is incremental and verifies")"
check "33b: a watcher that wrote nothing is not taken for one that sent both: what the phase before wrote is gone" "1|" \
	"$(S33_FROZEN="1 none clean thawed nothing" s33_freezing)"
check "33b: a guest with no agent is not graded" "N/A|" "$(S33_AGENT=no s33_freezing)"
check "33b: and that is said to be why" "the guest could not be frozen," \
	"$(S33_AGENT=no s33_stage >/dev/null; awk -F'\t' -v label="$s33_thawed" '$1 == label { print $2 }' "$WORK/s33/reasons" | cut -d' ' -f1-6)"
unset -f s33_freezing
unset s33_thawed

s33_fifth="five-signals: the fifth stop signal ends the run, and the run says so"
s33_next5="five-signals: the next sync is incremental, verifies and leaves no backup job"
# s33_tries PHASE -- how many times the stage ran PHASE
s33_tries() { s33_stage | grep -c "^ran $1: "; }
check "33c: a run that ends in success fails" 1 "$(S33_FIVE="0 fifth" s33_said "$s33_fifth")"
check "33c: one that says the fifth ends it without having logged the fourth fails" 1 "$(S33_FIVE="1 no4" s33_said "$s33_fifth")"
check "33c: one that logs the fifth as one more fails" 1 "$(S33_FIVE="1 goeson" s33_said "$s33_fifth")"
check "33c: a fifth signal that reaches the run at once: one try" 1 "$(s33_tries five-signals)"
check "33c: one that only does in the second try: two, and it is graded" "2|0" \
	"$(S33_FIVE_AT=2 s33_tries five-signals)|$(S33_FIVE_AT=2 s33_said "$s33_fifth")"
check "33c: in the third: three, and it is graded" "3|0" \
	"$(S33_FIVE_AT=3 s33_tries five-signals)|$(S33_FIVE_AT=3 s33_said "$s33_fifth")"
check "33c: never: three tries, and the check is not graded" "3|N/A" \
	"$(S33_FIVE_AT=never s33_tries five-signals)|$(S33_FIVE_AT=never s33_said "$s33_fifth")"
check "33c: and why is said" "in three tries the run had" \
	"$(S33_FIVE_AT=never s33_stage >/dev/null; awk -F'\t' -v label="$s33_fifth" '$1 == label { print $2 }' "$WORK/s33/reasons" | cut -d' ' -f1-6)"
check "33c: no try finds the log the try before it left: a line there would be taken for the new run's" "" \
	"$(S33_FIVE_AT=never s33_stage | grep '^stale ' | tr '\n' '|')"
check "33c: the sync after it is made whether or not the check was graded" 1 "$(S33_FIVE_AT=never s33_tries after-five-signals)"
check "33c: a next sync that copies in full fails" 1 "$(S33_AFTER5=full s33_said "$s33_next5")"
check "33c: a next sync that fails fails" 1 "$(S33_AFTER5=fail s33_said "$s33_next5")"
check "33c: a backup job still on the source after it fails" 1 "$(S33_AFTER5=job s33_said "$s33_next5")"
unset s33_fifth s33_next5

s33_kept="after-copy: a run whose checkpoint its cleanup removed does not record it on the replica"
s33_nextc="after-copy: the sync after a run stopped at the end of its copy is incremental and verifies"
check "33d: a replica that names the checkpoint the cleanup removed fails" 1 "$(S33_COPY="1 recorded" s33_said "$s33_kept")"
check "33d: a run that ends in success fails" 1 "$(S33_COPY="0 kept" s33_said "$s33_kept")"
check "33d: a replica whose checkpoint cannot be read proves nothing, and fails" 1 "$(S33_LAST=none s33_said "$s33_kept")"
check "33d: a signal that lands at once: one try" 1 "$(s33_tries after-copy)"
check "33d: one that lands only in the second try: two, graded against the checkpoint the first try left" "2|0" \
	"$(S33_COPY_AT=2 s33_tries after-copy)|$(S33_COPY_AT=2 s33_said "$s33_kept")"
check "33d: in the third: three, and it is graded" "3|0" \
	"$(S33_COPY_AT=3 s33_tries after-copy)|$(S33_COPY_AT=3 s33_said "$s33_kept")"
check "33d: never: three tries, and the check is not graded" "3|N/A" \
	"$(S33_COPY_AT=never s33_tries after-copy)|$(S33_COPY_AT=never s33_said "$s33_kept")"
check "33d: and why is said" "in three tries the signal did" \
	"$(S33_COPY_AT=never s33_stage >/dev/null; awk -F'\t' -v label="$s33_kept" '$1 == label { print $2 }' "$WORK/s33/reasons" | cut -d' ' -f1-6)"
check "33d: no try finds the log the try before it left" "" \
	"$(S33_COPY_AT=never s33_stage | grep '^stale ' | tr '\n' '|')"
check "33d: the sync after it is made whether or not the check was graded" 1 "$(S33_COPY_AT=never s33_tries after-after-copy)"
check "33d: a next sync that copies in full fails" 1 "$(S33_AFTERCOPY=full s33_said "$s33_nextc")"
check "33d: a next sync that fails fails" 1 "$(S33_AFTERCOPY=fail s33_said "$s33_nextc")"
unset s33_kept s33_nextc

s33_stopped="start: a run told to stop while its backup job is being started ends through its cleanup"
# s33_starting -- what that first check was given, and whether the stage thawed the guest itself
s33_starting() {
	printf '%s|%s' "$(s33_said "$s33_stopped")" "$([ -e "$WORK/s33/given-back" ] && echo thawed-by-the-stage)"
}
# s33_last3 -- the three checks of 33e, which the thirteen of 33f to 33k follow
s33_last3() { s33_rows | awk '{ print $(NF-15), $(NF-14), $(NF-13) }'; }
check "33e: the line the watcher signals on is what a run says when it starts its backup, incremental or full, and nothing else it says" "1 1 0 0" \
	"$(for line in 'INFO starting incremental pull backup parent_checkpoint=a' 'INFO starting full pull backup (no incremental bitmap)' 'ERROR sync failed error=start pull backup (tcp 127.0.0.1:10809): refused' 'INFO creating incremental checkpoint=a parent=b'; do echo "$line" | grep -c 'starting [a-z]* pull backup' || true; done | tr '\n' ' ' | sed 's/ $//')"
check "33e: a run that leaves nothing passes, and the stage does not thaw its guest" "0|" "$(s33_starting)"
check "33e: one that never logs its second signal fails" "1|" "$(S33_START="1 2 noline2 thawed nothing" s33_starting)"
check "33e: one that never says its cleanup is complete fails" "1|" "$(S33_START="1 2 nocomplete thawed nothing" s33_starting)"
check "33e: one that says it is exiting without it fails" "1|" "$(S33_START="1 2 forced thawed nothing" s33_starting)"
check "33e: one that ends in success fails" "1|" "$(S33_START="0 2 clean thawed nothing" s33_starting)"
check "33e: one that was sent a single signal fails" "1|" "$(S33_START="1 1 clean thawed nothing" s33_starting)"
check "33e: a guest left frozen fails, and the stage thaws it" "1|thawed-by-the-stage" "$(S33_START="1 2 clean frozen nothing" s33_starting)"
check "33e: a guest with no agent to ask passes: it cannot have been frozen" "0|" "$(S33_START="1 2 clean none nothing" s33_starting)"
check "33e: a backup job left on the source fails that check, and no other" "0 1 0" "$(S33_START="1 2 clean thawed job" s33_last3)"
check "33e: a checkpoint left on the source fails it too" "0 1 0" "$(S33_START="1 2 clean thawed checkpoint" s33_last3)"
check "33e: a next sync that copies in full fails" "0 0 1" "$(S33_AFTERSTART=full s33_last3)"
check "33e: a next sync that fails fails" "0 0 1" "$(S33_AFTERSTART=fail s33_last3)"
check "33e: signals that reach the run at once: one try" 1 "$(s33_tries start)"
check "33e: only in the second try: two, and it is graded" "2|0 0 0" \
	"$(S33_START_AT=2 s33_tries start)|$(S33_START_AT=2 s33_last3)"
check "33e: in the third: three, and it is graded" "3|0 0 0" \
	"$(S33_START_AT=3 s33_tries start)|$(S33_START_AT=3 s33_last3)"
check "33e: never: three tries, the first check is not graded, and what the last run left still is" "3|N/A 0 0" \
	"$(S33_START_AT=never s33_tries start)|$(S33_START_AT=never s33_last3)"
check "33e: and why is said" "in three tries the signals did" \
	"$(S33_START_AT=never s33_stage >/dev/null; awk -F'\t' -v label="$s33_stopped" '$1 == label { print $2 }' "$WORK/s33/reasons" | cut -d' ' -f1-6)"
check "33e: no try finds the log the try before it left" "" \
	"$(S33_START_AT=never s33_stage | grep '^stale ' | tr '\n' '|')"
check "33e: a try whose run completed is not held against the next: the checkpoints are read again before each try" "0 0 0" \
	"$(S33_START_AT=2 S33_START_MISS=completed s33_last3)"
check "33e: a watcher that wrote nothing is not taken for one that sent both: what the try before wrote is gone" "1|" \
	"$(S33_START_AT=2 S33_START_SILENT_AT=2 s33_starting)"
unset -f s33_starting s33_last3
unset s33_stopped

s33_rec="commit-killed: a run killed while it commits has left the record of that commit on the replica"
s33_down="commit-running: a sync stands down while a disk that record names is still being written"
s33_again="commit-killed: the next sync finishes that commit from its delta files and takes the record away"
s33_equal="commit-killed: the replica compares equal to its source after it"
s33_refused="delta-gone: a sync refuses a commit whose delta file is gone, and says that a rebuild repairs it"
s33_rebuilt="delta-gone: a rebuild repairs that replica and leaves no delta file beside its disks"
s33_synced="delta-gone: the rebuilt replica syncs incrementally and compares equal to its source"
# s33_last4 -- the four checks of 33f and 33g, which the three of 33h, the two
# of 33i and the four of 33j and 33k follow
s33_last4() { s33_rows | awk '{ print $(NF-12), $(NF-11), $(NF-10), $(NF-9) }'; }
# s33_gone3 -- the three checks of 33h, which the two of 33i and the four of
# 33j and 33k follow
s33_gone3() { s33_rows | awk '{ print $(NF-8), $(NF-7), $(NF-6) }'; }
# s33_aside2 -- the two checks of 33i, which the four of 33j and 33k follow
s33_aside2() { s33_rows | awk '{ print $(NF-5), $(NF-4) }'; }
# s33_stop4 -- the four checks of 33j and 33k, which are the stage's last
s33_stop4() { s33_rows | awk '{ print $(NF-3), $(NF-2), $(NF-1), $NF }'; }
# s33_did -- what the stage asked of the guest and of the target around the
# runs it kills and the rebuilds it makes, and the syncs of 33h and 33i that
# act on it among them, in order
s33_did() { s33_stage | sed -n 's/^did //p' | tr '\n' ' ' | sed 's/ $//'; }
# s33_why LABEL -- why that check was not graded, in the stage's last run
s33_why() { awk -F'\t' -v label="$1" '$1 == label { print $2 }' "$WORK/s33/reasons" | cut -d' ' -f1-6; }
# What 33f and 33g ask, what 33h asks after them, when each is staged at its
# first try, what 33i asks after those, and what 33j and 33k ask at the end.
# Each rebuild is noted with what it is made to do with the disks it replaces.
s33_fg="dirty ran over ahead begin /r/vdb.qcow2 end"
s33_h="dirty ran over ahead removed sync delta-gone plant /r/vdb.qcow2 sync rebuilt-delta-gone delete"
s33_i="removed swept plant /r/vda.qcow2 sync rebuilt-aside rename swept"
s33_jk="sync rebuild-held rename sync rebuild-marked rename sync rebuilt-after-stop configured swept"
check "33f: a run killed in its commit that left its record, and a next sync that finishes that commit: all four checks pass" "0 0 0 0" "$(s33_last4)"
check "33f: the guest is asked to write, the run is made, its commit is waited for, and only then is the replica looked at; 33g holds the disk that is ahead, and lets go of it" \
	"$s33_fg $s33_h $s33_i $s33_jk" "$(s33_did)"
check "33f: a guest that is not to be written to is not asked" "${s33_fg#dirty } ${s33_h#dirty } $s33_i $s33_jk" "$(S33_DIRTY=no s33_did)"
check "33f: nor is one whose agent runs no command" "${s33_fg#dirty } ${s33_h#dirty } $s33_i $s33_jk" "$(S33_EXEC=no s33_did)"
check "33f: a guest that could not write does not end the stage" 1 \
	"$(extract "$BENCH" stop_signal_killed_in_commit | grep -c '^		if \[ "\$GUEST_DIRTY" = yes \] && guest_exec_available; then guest_dirty || true; fi$')"
check "33f: a record that names another disk than the one that is ahead fails that check, and there is nothing for a sync to stand down for" \
	"1 N/A 0 0" "$(S33_KILLED=other s33_last4)"
check "33f: a vmsync that leaves no record fails it too, and the stage holds no disk" "1 N/A 0 0|dirty ran over ahead $s33_h $s33_i $s33_jk" \
	"$(S33_KILLED=norecord s33_last4)|$(S33_KILLED=norecord s33_did)"
check "33f: and why 33g is not graded then is said" "the replica has no record of" \
	"$(S33_KILLED=norecord s33_stage >/dev/null; s33_why "$s33_down")"
check "33f: a kill that leaves a disk ahead at once: one try" 1 "$(s33_tries commit-killed)"
check "33f: only in the second try: two, and it is graded" "2|0 0 0 0" \
	"$(S33_KILLED_AT=2 s33_tries commit-killed)|$(S33_KILLED_AT=2 s33_last4)"
check "33f: in the third: three, and it is graded" "3|0 0 0 0" \
	"$(S33_KILLED_AT=3 s33_tries commit-killed)|$(S33_KILLED_AT=3 s33_last4)"
check "33f: each try asks the guest to write anew, and looks at the replica once that run's commit is over" \
	"dirty ran over ahead dirty ran over ahead $s33_fg $s33_h $s33_i $s33_jk" "$(S33_KILLED_AT=3 s33_did)"
check "33f: never: three tries, none of the seven checks that follow is graded, nothing is held, and the stage goes straight on to 33i" \
	"3|N/A N/A N/A N/A|N/A N/A N/A|dirty ran over ahead dirty ran over ahead dirty ran over ahead $s33_i $s33_jk|ran commit-killed: |ran rebuilt-aside: -reinit|ran after-aside: -verify=fast" \
	"$(S33_KILLED_AT=never s33_tries commit-killed)|$(S33_KILLED_AT=never s33_last4)|$(S33_KILLED_AT=never s33_gone3)|$(S33_KILLED_AT=never s33_did)|$(S33_KILLED_AT=never s33_stage | grep '^ran ' | tail -7 | head -3 | tr '\n' '|' | sed 's/|$//')"
check "33f: and why is said for each of them" "in three tries no run was|it is staged on what a|no run was killed in its|no run was killed in its|it is staged on a run|no run was killed in its|no run was killed in its" \
	"$(S33_KILLED_AT=never s33_stage >/dev/null; printf '%s|%s|%s|%s|%s|%s|%s' "$(s33_why "$s33_rec")" "$(s33_why "$s33_down")" "$(s33_why "$s33_again")" "$(s33_why "$s33_equal")" "$(s33_why "$s33_refused")" "$(s33_why "$s33_rebuilt")" "$(s33_why "$s33_synced")")"
check "33f: no try finds the log the try before it left" "" \
	"$(S33_KILLED_AT=never s33_stage | grep '^stale ' | tr '\n' '|')"
check "33f: a next sync that fails fails that check, and the comparison after it is still made" "0 0 1 0" "$(S33_REPAIR=fail s33_last4)"
check "33f: a next sync that copies in full fails" "0 0 1 0" "$(S33_REPAIR=full s33_last4)"
check "33f: one that does not say it finished that commit fails" "0 0 1 0" "$(S33_REPAIR=silent s33_last4)"
check "33f: one after which the record is still on the replica fails" "0 0 1 0" "$(S33_REPAIR=kept s33_last4)"
check "33f: one after which a delta file is still beside a disk fails" "0 0 1 0" "$(S33_REPAIR=left s33_last4)"
check "33f: a comparison of every block that fails fails" "0 0 0 1" "$(S33_VERIFY=fail s33_last4)"
check "33f: one made by a full copy proves nothing about the sync before it, and fails" "0 0 0 1" "$(S33_VERIFY=full s33_last4)"
check "33g: the sync stands down with the exit of a run that found a lock held, says so, and leaves the replica as it was" 0 "$(s33_said "$s33_down")"
check "33g: one that ends in failure fails" "0 1 0 0" "$(S33_DURING="1 down same" s33_last4)"
check "33g: one that ends as if it had synced fails" 1 "$(S33_DURING="0 down same" s33_said "$s33_down")"
check "33g: one that does not say it stands down fails" 1 "$(S33_DURING="75 quiet same" s33_said "$s33_down")"
check "33g: one after which the replica's records or its files are not what they were fails" 1 \
	"$(S33_DURING="75 down changed" s33_said "$s33_down")"
check "33g: a writer that is gone when the sync has ended proves nothing, and fails" 1 "$(S33_HOLD=gone s33_said "$s33_down")"
check "33g: the writer is ended whatever the sync did" "$s33_fg $s33_h $s33_i $s33_jk" \
	"$(S33_DURING="1 quiet changed" s33_did)"
check "33g: a target on which no writer could be started: not graded, no sync is made beside nothing, what was left is still removed, and the rest is graded" \
	"0 SKIP 0 0|$s33_fg $s33_h $s33_i $s33_jk|0" \
	"$(S33_HOLD=no s33_last4)|$(S33_HOLD=no s33_did)|$(S33_HOLD=no s33_tries commit-running)"
check "33g: and why is said" "no qemu-nbd could be started on" "$(S33_HOLD=no s33_stage >/dev/null; s33_why "$s33_down")"

check "33h: a second run killed in its commit, its delta files removed, a sync that refuses and a rebuild that repairs: all three checks pass" "0 0 0" "$(s33_gone3)"
check "33h: the delta files are removed before the sync that has to refuse, and the file is planted after it, beside the disk that kill left ahead, before a rebuild that is made to delete" \
	"removed sync delta-gone plant /r/vdb.qcow2 sync rebuilt-delta-gone delete" "$(s33_did | sed -e 's/^.* ahead //' -e "s| $s33_i $s33_jk\$||")"
check "33h: that rebuild deletes whatever the bench is set to, and the bench's setting is given back after it" \
	"sync rebuilt-delta-gone delete|sync rebuilt-delta-gone delete|rename" \
	"$(S33_ACTION=rename s33_did | grep -o 'sync rebuilt-delta-gone [a-z]*')|$(S33_ACTION=delete s33_did | grep -o 'sync rebuilt-delta-gone [a-z]*')|$(S33_ACTION=rename S33_ASIDE=fail s33_stage >/dev/null; cat "$WORK/s33/knob")"
check "33h: a kill that leaves a disk ahead at once: one try" 1 "$(s33_tries delta-gone-killed)"
check "33h: only in the second try: two, and it is graded" "2|0 0 0" \
	"$(S33_GONE_AT=2 s33_tries delta-gone-killed)|$(S33_GONE_AT=2 s33_gone3)"
check "33h: in the third: three, and it is graded" "3|0 0 0" \
	"$(S33_GONE_AT=3 s33_tries delta-gone-killed)|$(S33_GONE_AT=3 s33_gone3)"
check "33h: never: three tries, none of its three checks is graded, nothing is removed or planted for it, and one ordinary sync puts right what the tries left before 33i" \
	"3|N/A N/A N/A|$s33_fg dirty ran over ahead dirty ran over ahead dirty ran over ahead $s33_i $s33_jk|ran after-delta-gone-killed: |ran rebuilt-aside: -reinit|ran after-aside: -verify=fast" \
	"$(S33_GONE_AT=never s33_tries delta-gone-killed)|$(S33_GONE_AT=never s33_gone3)|$(S33_GONE_AT=never s33_did)|$(S33_GONE_AT=never s33_stage | grep '^ran ' | tail -7 | head -3 | tr '\n' '|' | sed 's/|$//')"
check "33h: and why is said for each of them" "in three tries no second run|no second run was killed in|no second run was killed in" \
	"$(S33_GONE_AT=never s33_stage >/dev/null; printf '%s|%s|%s' "$(s33_why "$s33_refused")" "$(s33_why "$s33_rebuilt")" "$(s33_why "$s33_synced")")"
check "33h: no try finds the log the try before it left" "" \
	"$(S33_GONE_AT=never s33_stage | grep '^stale ' | tr '\n' '|')"
check "33h: the four checks before it are graded all the same" "0 0 0 0" "$(S33_GONE_AT=never s33_last4)"
check "33h: a kill that left a disk ahead and no record of its commit: not graded, and nothing is removed or planted for it" \
	"N/A N/A N/A|$s33_fg dirty ran over ahead $s33_i $s33_jk|ran after-delta-gone-killed: " \
	"$(S33_GONE_KILLED=norecord s33_gone3)|$(S33_GONE_KILLED=norecord s33_did)|$(S33_GONE_KILLED=norecord s33_stage | grep '^ran ' | tail -7 | head -1)"
check "33h: a record that an earlier sync left on the replica does not stand for a kill that left no disk ahead" \
	"N/A N/A N/A|$s33_fg dirty ran over ahead dirty ran over ahead dirty ran over ahead $s33_i $s33_jk" \
	"$(S33_REPAIR=kept S33_GONE_AT=never s33_gone3)|$(S33_REPAIR=kept S33_GONE_AT=never s33_did)"
check "33h: nor is one whose record names another disk than the one that is ahead" "N/A N/A N/A|$s33_fg dirty ran over ahead $s33_i $s33_jk" \
	"$(S33_GONE_KILLED=other s33_gone3)|$(S33_GONE_KILLED=other s33_did)"
check "33h: a sync that ends well fails: it copied into a replica whose commit nothing can finish" "1 0 0" "$(S33_GONE="0 refused same" s33_gone3)"
check "33h: one that stands down fails: no commit is at work for it to wait for" "1 0 0" "$(S33_GONE="75 refused same" s33_gone3)"
check "33h: one that fails and does not say that the delta file is gone fails" 1 "$(S33_GONE="1 nogone same" s33_said "$s33_refused")"
check "33h: one that does not say that a rebuild repairs the replica fails" 1 "$(S33_GONE="1 noadvice same" s33_said "$s33_refused")"
check "33h: one that says nothing of either fails" 1 "$(S33_GONE="1 quiet same" s33_said "$s33_refused")"
check "33h: one after which the replica's records or its files are not what they were fails" 1 \
	"$(S33_GONE="1 refused changed" s33_said "$s33_refused")"
check "33h: the rebuild is made, and the comparison after it, whatever that sync did" \
	"$s33_fg $s33_h $s33_i $s33_jk|ran delta-gone: |ran rebuilt-delta-gone: -reinit|ran verified-delta-gone: -verify=full" \
	"$(S33_GONE="0 quiet changed" s33_did)|$(S33_GONE="0 quiet changed" s33_stage | grep '^ran ' | tail -9 | head -3 | tr '\n' '|' | sed 's/|$//')"
check "33h: a rebuild that fails fails that check, and the comparison after it is still made" "0 1 0" "$(S33_REBUILD=fail s33_gone3)"
check "33h: one that does not say it removed delta files fails" "0 1 0" "$(S33_REBUILD=silent s33_gone3)"
check "33h: one after which the record is still on the replica fails" "0 1 0" "$(S33_REBUILD=kept s33_gone3)"
check "33h: one that leaves the planted file beside the disk fails" "0 1 0" "$(S33_REBUILD=left s33_gone3)"
check "33h: a comparison of every block that fails fails" "0 0 1" "$(S33_GONE_VERIFY=fail s33_gone3)"
check "33h: one made by a full copy proves nothing about the pair, and fails" "0 0 1" "$(S33_GONE_VERIFY=full s33_gone3)"

s33_aside="aside: a rebuild that sets a disk aside sets the delta files beside it aside under its name"
s33_after_aside="aside: the sync after that rebuild is incremental and verifies"
check "33i: a rebuild that sets the disk aside and, under its name, the file left beside it, and an incremental sync after it: both checks pass" "0 0" "$(s33_aside2)"
check "33i: what the kills left beside the disks is removed and what an earlier rebuild set aside is swept, the file is planted beside the first disk of the replica, the rebuild is made to set aside, and what it set aside is swept before the sync after it" \
	"$s33_i" "$(s33_did | sed -e 's/^.* delete //' -e "s| $s33_jk\$||")"
check "33i: that rebuild sets aside whatever the bench is set to, and the bench's setting is given back after it" \
	"sync rebuilt-aside rename|sync rebuilt-aside rename|delete|configured" \
	"$(S33_ACTION=delete s33_did | grep -o 'sync rebuilt-aside [a-z]*')|$(S33_ACTION=rename s33_did | grep -o 'sync rebuilt-aside [a-z]*')|$(S33_ACTION=delete S33_ASIDE=fail s33_stage >/dev/null; cat "$WORK/s33/knob")|$(S33_KILLED_AT=never s33_stage >/dev/null; cat "$WORK/s33/knob")"
check "33i: it is made, and graded, when no run was killed in its commit" "0 0" "$(S33_KILLED_AT=never s33_aside2)"
check "33i: and when the second kill staged nothing" "0 0" "$(S33_GONE_AT=never s33_aside2)"
check "33i: a rebuild that fails fails that check, and the sync after it is still made" "1 0|ran after-aside: -verify=fast" \
	"$(S33_ASIDE=fail s33_aside2)|$(S33_ASIDE=fail s33_stage | grep '^ran ' | sed -n '/^ran rebuilt-aside/{n;p;}')"
check "33i: one that does not say it set delta files aside fails" "1 0" "$(S33_ASIDE=silent s33_aside2)"
check "33i: one that leaves the file beside the new disk fails" "1 0" "$(S33_ASIDE=left s33_aside2)"
check "33i: one that sets it aside and leaves it beside the new disk as well fails: a promotion refuses over it" "1 0" "$(S33_ASIDE=copied s33_aside2)"
check "33i: one that removes it fails: it is what would complete a disk whose commit did not end" "1 0" "$(S33_ASIDE=removed s33_aside2)"
check "33i: one that sets it aside under the name it had fails: a promotion finds it beside the new disk" "1 0" "$(S33_ASIDE=kept s33_aside2)"
check "33i: one that sets it aside under another stamp than its disk's fails" "1 0" "$(S33_ASIDE=stamps s33_aside2)"
check "33i: one that sets aside more than the disk and that file fails" "1 0" "$(S33_ASIDE=more s33_aside2)"
check "33i: a sync after it that copies in full fails" "0 1" "$(S33_AFTER_ASIDE=full s33_aside2)"
check "33i: a sync after it that fails fails" "0 1" "$(S33_AFTER_ASIDE=fail s33_aside2)"
check "33i: a replica whose disks cannot be read: neither check is graded, and nothing is removed, swept, planted or rebuilt" \
	"N/A N/A|$s33_fg $s33_h|ran verified-delta-gone: -verify=full" \
	"$(S33_DISKS=none s33_aside2)|$(S33_DISKS=none s33_did)|$(S33_DISKS=none s33_stage | grep '^ran ' | tail -1)"
check "33i: and why is said for both" "the disks of s33-tgt could not|no rebuild was made" \
	"$(S33_DISKS=none s33_stage >/dev/null; printf '%s|%s' "$(s33_why "$s33_aside")" "$(s33_why "$s33_after_aside")")"
check "33i: the checks before it are graded all the same" "0 0 0" "$(S33_ASIDE=removed s33_gone3)"

s33_held="rebuild-held: a rebuild told to stop before it marks the replica leaves the target as it was"
s33_source="rebuild-held: that rebuild had finished with the source before it was held"
s33_marked="rebuild-marked: a rebuild told to stop once it has marked the replica sets its disks aside before it ends"
s33_repaired="rebuild-marked: a rebuild repairs that replica, and the sync after it is incremental and verifies"
check "33j, 33k: a rebuild held and told to stop that leaves the target as it was, one told to stop after its record that sets every disk aside under the stamp the record names, a rebuild that repairs and an incremental sync after it: all four checks pass" \
	"0 0 0 0" "$(s33_stop4)"
check "33j, 33k: both rebuilds that are told to stop are made to set aside, the one that repairs after them does what the bench is set to, what they set aside is swept before the last sync, and the bench's setting is given back" \
	"$s33_jk|sync rebuild-held rename sync rebuild-marked rename sync rebuilt-after-stop delete swept|delete|delete" \
	"$(s33_did | sed 's/^.* sync rebuild-held /sync rebuild-held /')|$(S33_ACTION=delete s33_did | sed 's/^.* sync rebuild-held /sync rebuild-held /')|$(S33_ACTION=delete s33_stage >/dev/null; cat "$WORK/s33/knob")|$(S33_ACTION=delete S33_HOLD_KNOWN=no s33_stage >/dev/null; cat "$WORK/s33/knob")"
check "33j: a rebuild that writes its record all the same fails, and so does 33k after it: the record it keeps names a stamp no disk is set aside under" \
	"1 0 1 0" "$(S33_HELD="1 1 clean marked dropped" s33_stop4)"
check "33j: one that sets a disk aside and writes no record fails" "1 0 0 0" "$(S33_HELD="1 1 clean moved dropped" s33_stop4)"
check "33j: one that writes to a disk fails" "1 0 0 0" "$(S33_HELD="1 1 clean written dropped" s33_stop4)"
check "33j: one that ends in success was not stopped, and fails" "1 0 0 0" "$(S33_HELD="0 1 clean asis dropped" s33_stop4)"
check "33j: one that was sent no signal fails" "1 0 0 0" "$(S33_HELD="1 0 clean asis dropped" s33_stop4)"
check "33j: one that was sent two fails: one is what the watcher is asked for" "1 0 0 0" "$(S33_HELD="1 2 clean asis dropped" s33_stop4)"
check "33j: a watcher that wrote nothing is not taken for one that sent it: what an earlier phase wrote is gone" "1 0 0 0" "$(S33_HELD="1 none clean asis dropped" s33_stop4)"
check "33j: one that never says its cleanup is complete fails" "1 0 0 0" "$(S33_HELD="1 1 nocomplete asis dropped" s33_stop4)"
check "33j: a rebuild that is held with the source's chain still there fails the second check, and no other" "0 1 0 0" "$(S33_HELD="1 1 clean asis kept" s33_stop4)"
check "33j: a source that had no chain before the rebuild proves nothing, and fails it" "0 1 0 0" "$(S33_CHAIN=none s33_stop4)"
check "33j: another tool's checkpoint on the source is not vmsync's: a rebuild that drops its own passes beside it, and a source that holds no other still proves nothing" \
	"0 0 0 0|0 1 0 0" "$(S33_OTHER=yes s33_stop4)|$(S33_OTHER=yes S33_CHAIN=none s33_stop4)"
check "33j: a run that says its own refusal in place of the cleanup's last line passes: whichever of the two is over first says how the run ended" \
	"0 0 0 0" "$(S33_HELD="1 1 refused asis dropped" s33_stop4)"
check "33j: one that leaves the disks and the record alone and takes away the checkpoint the replica records fails" "1 0 0 0" "$(S33_HELD="1 1 clean forgot dropped" s33_stop4)"
check "33j: a target whose files cannot be listed reads the same twice, which is no reading: it fails" "1 0 0 0" "$(S33_FILES=unread s33_stop4)"
check "33j: a replica that is marked before the rebuild proves nothing either, though the rebuild leaves it as it was: it fails, and so does 33k, which finds a record that names another stamp" \
	"1 0 1 0" "$(S33_FOUND=marked s33_stop4)"
check "33j, 33k: a vmsync that knows neither fault fails the first check of each, 33j's second is not graded, and 33k is made all the same" \
	"1 N/A 1 0|ran rebuild-marked: -reinit -test=stall-after-record" \
	"$(S33_HOLD_KNOWN=no s33_stop4)|$(S33_HOLD_KNOWN=no s33_stage | grep '^ran ' | sed -n '/^ran rebuild-held/{n;p;}')"
check "33j: and why is said" "no rebuild was held" "$(S33_HOLD_KNOWN=no s33_stage >/dev/null; s33_why "$s33_source")"
check "33k: a rebuild that leaves every disk in place under its record fails, and no other check does" "0 0 1 0" "$(S33_MARKED="1 1 inplace" s33_stop4)"
check "33k: one that set the first disk aside and not the second fails" "0 0 1 0" "$(S33_MARKED="1 1 one" s33_stop4)"
check "33k: one that set the second aside and not the first fails" "0 0 1 0" "$(S33_MARKED="1 1 second" s33_stop4)"
check "33k: disks set aside under another stamp than the record names fail" "0 0 1 0" "$(S33_MARKED="1 1 otherstamp" s33_stop4)"
check "33k: delta files set aside under that stamp do not stand for their disks" "0 0 1 0" "$(S33_MARKED="1 1 deltas" s33_stop4)"
check "33k: a record that names no stamp fails" "0 0 1 0" "$(S33_MARKED="1 1 nostamp" s33_stop4)"
check "33k: no record at all fails" "0 0 1 0" "$(S33_MARKED="1 1 norecord" s33_stop4)"
check "33k: a rebuild that ended in success was not stopped, and fails" "0 0 1 0" "$(S33_MARKED="0 1 aside" s33_stop4)"
check "33k: one that was sent no signal fails" "0 0 1 0" "$(S33_MARKED="1 0 aside" s33_stop4)"
check "33k: one that was sent two fails: one is what the watcher is asked for" "0 0 1 0" "$(S33_MARKED="1 2 aside" s33_stop4)"
check "33k: a watcher that wrote nothing is not taken for one that sent it: what 33j's wrote is gone" "0 0 1 0" "$(S33_MARKED="1 none aside" s33_stop4)"
check "33k: a rebuild after it that fails fails the last check, and the sync after it is still made" \
	"0 0 0 1|ran after-rebuilt-after-stop: -verify=fast" \
	"$(S33_REPAIRED=fail s33_stop4)|$(S33_REPAIRED=fail s33_stage | grep '^ran ' | sed -n '/^ran rebuilt-after-stop/{n;p;}')"
check "33k: one after which the record is still on the replica fails" "0 0 0 1" "$(S33_REPAIRED=kept s33_stop4)"
check "33k: a sync after it that copies in full fails" "0 0 0 1" "$(S33_AFTER_STOP=full s33_stop4)"
check "33k: a sync after it that fails fails" "0 0 0 1" "$(S33_AFTER_STOP=fail s33_stop4)"
check "33j, 33k: a replica whose disks cannot be read: none of the four is graded, no rebuild is told to stop, and the bench's setting is as it was" \
	"N/A N/A N/A N/A|0 0 0|configured" \
	"$(S33_DISKS=none s33_stop4)|$(S33_DISKS=none s33_tries rebuild-held) $(S33_DISKS=none s33_tries rebuild-marked) $(S33_DISKS=none s33_tries rebuilt-after-stop)|$(S33_DISKS=none s33_stage >/dev/null; cat "$WORK/s33/knob")"
check "33j, 33k: and why is said for each" "the disks of s33-tgt could not|no rebuild was held|no rebuild was stopped|no rebuild was stopped" \
	"$(S33_DISKS=none s33_stage >/dev/null; printf '%s|%s|%s|%s' "$(s33_why "$s33_held")" "$(s33_why "$s33_source")" "$(s33_why "$s33_marked")" "$(s33_why "$s33_repaired")")"
# s33_says LABEL TEXT -- 1 when the stage's last run failed that check and said
# TEXT of it, 0 when it did not
s33_says() { awk -F'\t' -v label="$1" '$1 == label { print $2 }' "$WORK/s33/failed" 2>/dev/null | grep -c -F -- "$2" || true; }
check "33j: a vmsync that does not know the fault is said to lack it" 1 \
	"$(S33_HOLD_KNOWN=no s33_stage >/dev/null; s33_says "$s33_held" "this vmsync does not know -test=stall-after-chain-drop")"
check "33k: a vmsync that does not know its fault is said to lack it" 1 \
	"$(S33_HOLD_KNOWN=no s33_stage >/dev/null; s33_says "$s33_marked" "this vmsync does not know -test=stall-after-record")"
check "33j: a failed first check says what was sent and how the run ended, and shows the record it left" "1 1" \
	"$(S33_HELD="1 1 clean marked dropped" s33_stage >/dev/null; printf '%s %s' "$(s33_says "$s33_held" "1 of 1 signal was sent while -test=stall-after-chain-drop held the rebuild, exit=1")" "$(s33_says "$s33_held" "is 'verb=reinit,at=1766900200,action=a1,host=s33,aside=1766900200' after it, want none")")"
check "33j: and it shows the target before the rebuild and after it" "1 1" \
	"$(S33_HELD="1 1 clean moved dropped" s33_stage >/dev/null; printf '%s %s' "$(s33_says "$s33_held" "/r/vda.qcow2 9 9;/r/vdb.qcow2 9 9;' and after it '")" "$(s33_says "$s33_held" "/r/vda.qcow2.vmsync-replaced-1766900200 9 9;/r/vdb.qcow2 9 9;', want them the same")")"
check "33j: a failed second check shows the source's checkpoints before the rebuild and after it" "1 1" \
	"$(S33_CHAIN=none s33_stage >/dev/null; s33_says "$s33_source" "were '' before that rebuild, want some, and are '' after it, want none") $(S33_HELD="1 1 clean asis kept" s33_stage >/dev/null; s33_says "$s33_source" "before that rebuild, want some, and are 'vmsync-cpt-")"
check "33k: a failed check says what was sent and how the run ended, shows the record, and names the disks that are still in place" "1 1 1" \
	"$(S33_MARKED="1 1 one" s33_stage >/dev/null; printf '%s %s %s' "$(s33_says "$s33_marked" "1 of 1 signal was sent while -test=stall-after-record held the rebuild past its record, exit=1")" "$(s33_says "$s33_marked" "is 'verb=reinit,at=1766900300,action=a2,host=s33,aside=1766900300' after it, want one that names the stamp")" "$(s33_says "$s33_marked" "are '/r/vdb.qcow2 ', want none")")"
check "33k: a failed last check shows the record the rebuild left and how the sync after it ended" 1 \
	"$(S33_REPAIRED=kept s33_stage >/dev/null; s33_says "$s33_repaired" "is 'verb=reinit,at=1766900300,action=a2,host=s33,aside=1766900300' after it, want none. The sync after it: exit=0")"
check "33j, 33k: they are made, and graded, when no run was killed in its commit" "0 0 0 0" "$(S33_KILLED_AT=never s33_stop4)"
check "33j, 33k: and when the second kill staged nothing" "0 0 0 0" "$(S33_GONE_AT=never s33_stop4)"
check "33j, 33k: the checks before them are graded all the same" "0 0" "$(S33_MARKED="1 1 inplace" s33_aside2)"
check "33j, 33k: no phase finds the log an earlier one left" "" "$(s33_stage | grep '^stale ' | tr '\n' '|')"
check "a pair that syncs at the end of the stage is not rebuilt once more" "0 0 0 0 0" \
	"$(s33_tries rebuilt-after-commit-killed) $(S33_GONE_VERIFY=fail s33_tries rebuilt-after-commit-killed) $(S33_GONE_AT=never S33_AFTER_GONE=fail s33_tries rebuilt-after-commit-killed) $(S33_ASIDE=fail s33_tries rebuilt-after-commit-killed) $(S33_AFTER_ASIDE=fail s33_tries rebuilt-after-commit-killed)"
check "one that does not is, so that what runs after this stage has a pair that syncs" \
	"ran after-rebuilt-after-stop: -verify=fast|ran rebuilt-after-commit-killed: -reinit" \
	"$(S33_AFTER_STOP=fail s33_stage | grep '^ran ' | tail -2 | tr '\n' '|' | sed 's/|$//')"
unset -f s33_tries s33_last4 s33_gone3 s33_aside2 s33_stop4 s33_did s33_why s33_says
unset s33_rec s33_down s33_again s33_equal s33_refused s33_rebuilt s33_synced s33_fg s33_h s33_i s33_jk s33_aside s33_after_aside s33_held s33_source s33_marked s33_repaired

# WHAT THE STAGE STANDS DOWN FOR, before it runs anything.
check "no TAMPER_DISK_DEV: stood down, nothing synced" \
	"precondition=SKIP TAMPER_DISK_DEV unset" "$(TAMPER_DISK_DEV="" s33_stage)"
check "a source that is not running: stood down, nothing synced" \
	"precondition=SKIP source not running" "$(S33_STATE="shut off" s33_stage)"
check "a backup job already running on the source: stood down, nothing synced" \
	"precondition=SKIP a backup job is already running" "$(S33_BUSY=yes s33_stage)"
check "a target that is not shut off: nothing synced" "" "$(S33_TARGET=running s33_stage)"
check "a dry run: nothing synced" "dryrun=SKIP dry run" "$(DRY_RUN=yes s33_stage)"
check "a baseline sync that fails: stood down after it" \
	"ran baseline: |precondition=SKIP baseline sync failed" "$(S33_BASELINE=1 s33_stage | tr '\n' '|' | sed 's/|$//')"

# AND ITS SHAPE: every watcher is started on a log the stage has just removed,
# before the run it watches, and ended after it, whatever that run did.
s33_code() { extract "$BENCH" stage_stop_signal | grep -v '^[[:space:]]*#'; }
check "each of the five runs the stage watches itself: watcher started, run, watcher ended, and what an earlier phase or try left is removed first" \
	'send|sync two-signals|kill|wait|rm sent|send|sync frozen|kill|wait|rm five-signals|send|sync five-signals|kill|wait|rm after-copy|copy|sync after-copy|kill|wait|rm start|rm sent|send|sync start|kill|wait' \
	"$(s33_code | sed -n -e 's/^[[:space:]]*rm -f "\$RUN_DIR\/logs\/\$sc\.\([a-z-]*\)\.log"$/rm \1/p' -e 's/^[[:space:]]*rm -f "\$out"$/rm sent/p' \
		-e 's/^[[:space:]]*stop_signal_send .* &$/send/p' -e 's/^[[:space:]]*stop_signal_after_copy .* &$/copy/p' -e 's/^[[:space:]]*stop_signal_kill_at_commit .* &$/killer/p' \
		-e 's/^[[:space:]]*bench_sync "\$sc" \(two-signals\|frozen\|five-signals\|after-copy\|start\|commit-killed\)\( .*\)\{0,1\}$/sync \1/p' \
		-e 's/^[[:space:]]*kill "\$watch" 2>\/dev\/null || true$/kill/p' -e 's/^[[:space:]]*wait "\$watch" 2>\/dev\/null || true$/wait/p' | tr '\n' '|' | sed 's/|$//')"
check "the watcher's process is the one the stage ends" 5 "$(s33_code | grep -c '^[[:space:]]*watch=\$!$')"
# The run that is killed in its commit is watched the same way, by the function
# the stage makes it with, for whichever phase that is.
s33_killed_code() { extract "$BENCH" stop_signal_killed_in_commit | grep -v '^[[:space:]]*#'; }
check "the run that is killed in its commit: the log of the try before is removed, the watcher started, the run made, the watcher ended, and only then is its commit waited for and the replica looked at" \
	'rm|killer|watch|sync|kill|wait|over|ahead' \
	"$(s33_killed_code | sed -n -e 's/^[[:space:]]*rm -f "\$RUN_DIR\/logs\/\$sc\.\$phase\.log"$/rm/p' \
		-e 's/^[[:space:]]*stop_signal_kill_at_commit "\$RUN_DIR\/logs\/\$sc\.\$phase\.log" "\$RUN_DIR\/prom\/\$sc\.\$phase\.prom" &$/killer/p' \
		-e 's/^[[:space:]]*watch=\$!$/watch/p' -e 's/^[[:space:]]*bench_sync "\$sc" "\$phase"$/sync/p' \
		-e 's/^[[:space:]]*kill "\$watch" 2>\/dev\/null || true$/kill/p' -e 's/^[[:space:]]*wait "\$watch" 2>\/dev\/null || true$/wait/p' \
		-e 's/^[[:space:]]*stop_signal_commit_over$/over/p' -e 's/^[[:space:]]*STOP_SIGNAL_AHEAD="\$(stop_signal_disk_ahead)"$/ahead/p' | tr '\n' '|' | sed 's/|$//')"
check "it tries three times at the most, and stops at the first try that left a disk ahead" "1 1" \
	"$(s33_killed_code | grep -c '^	while \[ "\$try" -lt 3 \]; do$') $(s33_killed_code | grep -c '^		\[ -z "\$STOP_SIGNAL_AHEAD" \] || break$')"
check "the stage makes that run once for 33f and once for 33h, and reads what it left right after each" \
	'killed commit-killed|ahead|killed delta-gone-killed|ahead' \
	"$(s33_code | sed -n -e 's/^	stop_signal_killed_in_commit "\$sc" \([a-z-]*\)$/killed \1/p' -e 's/^	ahead="\$STOP_SIGNAL_AHEAD"$/ahead/p' | tr '\n' '|' | sed 's/|$//')"
# 33h's rebuild and 33i's each run under an action of their own, and the bench's
# setting is put back on the line after the rebuild.
check "33h: the bench's setting is kept, the rebuild is made to delete, and the setting is put back right after it" \
	'save|delete|rebuild|restore' \
	"$(s33_code | sed -n -e 's/^		saved_action="\$REPLACED_DISK_ACTION"$/save/p' -e 's/^		REPLACED_DISK_ACTION=delete$/delete/p' \
		-e 's/^		bench_sync "\$sc" rebuilt-delta-gone -reinit$/rebuild/p' -e 's/^		REPLACED_DISK_ACTION="\$saved_action"$/restore/p' | tr '\n' '|' | sed 's/|$//')"
s33_aside_code() { extract "$BENCH" stop_signal_sets_aside | grep -v '^[[:space:]]*#'; }
check "33i: the ground is cleared, the file planted, the bench's setting kept, the rebuild made to set aside, the setting put back right after it, and only then is the target looked at" \
	'clear|sweep|plant|save|rename|rebuild|restore|left|aside|sweep|sync' \
	"$(s33_aside_code | sed -n -e 's/^	stop_signal_remove_delta_files$/clear/p' -e 's/^	sweep_replaced_disks$/sweep/p' -e 's/^	stop_signal_plant_delta_file "\$disk"$/plant/p' \
		-e 's/^	saved_action="\$REPLACED_DISK_ACTION"$/save/p' -e 's/^	REPLACED_DISK_ACTION=rename$/rename/p' \
		-e 's/^	bench_sync "\$sc" rebuilt-aside -reinit$/rebuild/p' -e 's/^	REPLACED_DISK_ACTION="\$saved_action"$/restore/p' \
		-e 's/^	left="\$(stop_signal_delta_files)"$/left/p' -e 's/^	aside="\$(stop_signal_aside_files "\$disk")"$/aside/p' \
		-e 's/^	bench_sync "\$sc" after-aside -verify=fast$/sync/p' | tr '\n' '|' | sed 's/|$//')"
check "33i: the disk it leaves the file beside is the first of the replica's, read the way the bench's shell options allow" "1 1" \
	"$(s33_aside_code | grep -c '^	mapfile -t disks < <(target_disk_paths)$') $(s33_aside_code | grep -c '^	disk="\${disks\[0\]:-}"$')"
check "the stage makes 33i, and 33j and 33k right after it, at both of its ends: where no run was killed in its commit, right before it returns, and after 33h" \
	'aside|stopped|return|aside|stopped' \
	"$(s33_code | sed -n -e '/^		stop_signal_sets_aside "\$sc"$/{s//aside/p;n;s/^		stop_signal_stopped_rebuild "\$sc"$/stopped/p;n;s/^		return 0$/return/p;}' -e 's/^	stop_signal_sets_aside "\$sc"$/aside/p' -e 's/^	stop_signal_stopped_rebuild "\$sc"$/stopped/p' | tr '\n' '|' | sed 's/|$//')"
s33_stop_code() { extract "$BENCH" stop_signal_stopped_rebuild | grep -v '^[[:space:]]*#'; }
check "33j, 33k: the bench's setting is kept and both rebuilds are made to set aside; for each, what an earlier phase or try left is removed, the watcher started, the run made and the watcher ended; the pair is read before the first and after it; and the setting is put back right after the second" \
	'save|rename|before|own before|rm|send held|watch|sync held|kill|wait|after|own after|rm|send marked|watch|sync marked|restore|kill|wait' \
	"$(s33_stop_code | sed -n -e 's/^	saved_action="\$REPLACED_DISK_ACTION"$/save/p' -e 's/^	REPLACED_DISK_ACTION=rename$/rename/p' \
		-e 's/^	before="\$(interrupted_reinit_state)"$/before/p' -e 's/^	after="\$(interrupted_reinit_state)"$/after/p' \
		-e 's/^	own_before="\$(source_own_checkpoints | tr .*$/own before/p' -e 's/^	own_after="\$(source_own_checkpoints | tr .*$/own after/p' \
		-e 's/^	rm -f "\$out" "\$RUN_DIR\/logs\/\$sc\.rebuild-\(held\|marked\)\.log"$/rm/p' \
		-e 's/^	stop_signal_send "\$RUN_DIR\/logs\/\$sc\.rebuild-held\.log" .* 1 "\$out" &$/send held/p' \
		-e 's/^	stop_signal_send "\$RUN_DIR\/logs\/\$sc\.rebuild-marked\.log" .* 1 "\$out" &$/send marked/p' \
		-e 's/^	watch=\$!$/watch/p' -e 's/^	bench_sync "\$sc" rebuild-held -reinit -test=stall-after-chain-drop$/sync held/p' \
		-e 's/^	bench_sync "\$sc" rebuild-marked -reinit -test=stall-after-record$/sync marked/p' -e 's/^	REPLACED_DISK_ACTION="\$saved_action"$/restore/p' \
		-e 's/^	kill "\$watch" 2>\/dev\/null || true$/kill/p' -e 's/^	wait "\$watch" 2>\/dev\/null || true$/wait/p' | tr '\n' '|' | sed 's/|$//')"
check "33k: the record is read once the stopped rebuild has ended and again after the rebuild that repairs, and what was set aside is swept between that rebuild and the sync after it" \
	'record|repair|record|sweep|sync' \
	"$(s33_stop_code | sed -n -e 's/^	record="\$(replica_incomplete "\$TARGET_URI" "\$TARGET_DOMAIN")"$/record/p' -e 's/^	bench_sync "\$sc" rebuilt-after-stop -reinit$/repair/p' \
		-e 's/^	sweep_replaced_disks$/sweep/p' -e 's/^	bench_sync "\$sc" after-rebuilt-after-stop -verify=fast$/sync/p' | tr '\n' '|' | sed 's/|$//')"
check "33k: the stamp is the one the record names, read by its own key, and the disks are asked for under that stamp" "1 1" \
	"$(s33_stop_code | grep -c '^	stamp="\$(replica_incomplete_key "\$record" aside)"$') $(s33_stop_code | grep -c '^	missing="\$(stop_signal_set_aside_under "\$stamp")"$')"
check "33j, 33k: the disks of the replica are read the way the bench's shell options allow, before anything is set or run" "1 1 mapfile" \
	"$(s33_stop_code | grep -c '^	mapfile -t disks < <(target_disk_paths)$') $(s33_stop_code | grep -c '^	if \[ "\${#disks\[@\]}" = 0 \]; then$') $(s33_stop_code | sed -n -e 's/^	mapfile -t disks < <(target_disk_paths)$/mapfile/p' -e 's/^	saved_action="\$REPLACED_DISK_ACTION"$/save/p' | head -1)"
unset -f s33_killed_code s33_aside_code s33_stop_code
# WHERE A STAGE HAS TO BE LISTED to be run at all: the list behind `--stages
# all`, the dispatcher, and --help.
check "the stage is in the list of all stages, after stage 32" 1 \
	"$(grep -c '^ALL_STAGES=".*,frozen-start,stop-signal"$' "$BENCH")"
check "the dispatcher runs it" 1 \
	"$(grep -c '^        stop-signal) stage_stop_signal || stage_rc=\$? ;;$' "$BENCH")"
check "--help lists it as stage 33" 1 \
	"$(grep -c '^ *33  stop-signal$' "$BENCH")"
check "its rows are its own, and it is numbered 33" "^(stop-signal|precondition)\$ 33" "$(stage_pattern stop-signal) $(stage_number stop-signal)"
check "its rows are kept out of the matrix's verdict" 1 "$(grep -c "^NON_MATRIX_SCENARIOS='.*|stop-signal\\$)'\$" "$BENCH")"
check "the report has its section, with its own rows and its own note when it has none" "1 1 1 1" \
	"$(grep -c '^                echo "## Stage 33: a stop signal ends a run through its cleanup"$' "$BENCH") $(grep -c "^                if awk -F, 'NR>1 && \$1==\"stop-signal\" { found=1 } END { exit !found }' \"\$CSV\"; then\$" "$BENCH") $(grep -c 'NR>1 && \$1=="stop-signal" { ph = \$2; gsub(/_/, " ", ph); printf ' "$BENCH") $(grep -c '^                        section_no_rows_note stop-signal "opt in with ' "$BENCH")"
unset -f s33_stage s33_said s33_rows s33_runs s33_code s33_process s33_end stage_stop_signal stop_signal_run_pid stop_signal_send stop_signal_after_copy stop_signal_ended_clean stop_signal_before_start
unset -f stop_signal_kill_at_commit stop_signal_commit_over stop_signal_disk_ahead stop_signal_record_names stop_signal_replica_state stop_signal_hold_begin stop_signal_hold_alive stop_signal_hold_end
unset -f stop_signal_killed_in_commit stop_signal_delta_patterns stop_signal_delta_files stop_signal_remove_delta_files stop_signal_plant_delta_file
unset -f stop_signal_aside_files stop_signal_aside_pair stop_signal_sets_aside target_disk_paths sweep_replaced_disks
unset -f stop_signal_set_aside_under stop_signal_stopped_rebuild replica_incomplete replica_incomplete_key interrupted_reinit_state
unset STOP_SIGNAL_AHEAD REPLACED_DISK_ACTION
unset -f frozen_start_left_clean frozen_start_guest_state dom_state stage_needs_target_shutoff virsh_uri source_job_export source_own_checkpoints vmsync_meta_field
unset -f bench_sync bench_sync_ok bench_sync_hint log_reason said fault again cleaned forced told leaves next watched
unset -f guest_exec_available guest_dirty disk_source_path ssh_host_cmd
unset TAMPER_DISK_DEV SOURCE_URI TARGET_URI SOURCE_DOMAIN TARGET_DOMAIN TARGET_HOST GUEST_DIRTY CONF RUN_DIR RUN_LOG RUN_RC VMSYNC_BIN DRY_RUN s33_bin s33_prom s33_two s33_cleaned s33_forced
eval "$(extract "$BENCH" fo_check)"
eval "$(extract "$BENCH" ungraded_row)"
echo
if [ "$SKIPPED" -ne 0 ]; then
	printf '%d passed, %d failed -- the sweep cases were SKIPPED on this machine, so a clean run here does not mean the sweep is safe\n' "$PASS" "$FAIL"
else
	printf '%d passed, %d failed\n' "$PASS" "$FAIL"
fi
[ "$FAIL" -eq 0 ]
