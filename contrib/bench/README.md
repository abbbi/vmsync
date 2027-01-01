# vmsync benchmark / integration harness

A Bash harness that drives a real `vmsync` binary against a real
source/target VM pair on a preprod server, across the full range of
transport settings, and reports sync times (and bytes transferred, where
available) for each. It also exercises `-reinit`, `-reinit-after-failures`,
all three `-verify` modes with deliberate target-side disk tampering to
confirm mismatch detection actually works, and the external-snapshot
lifecycle (syncing while a source-side external snapshot exists, then
again after it's removed) -- not just that the flags are accepted.

## Requirements

Bench should be given a running test VM, ideally with multiple disks
to exercise all paths.

It needs to be tun on a machine that has libvirt installed, as well as
libxml2 package. It also needs another machine with libvirt installed 
as replica target.

One stage, `relay-keepalive` (31), also needs the machine that runs the bench
to reach the **source** host over ssh. When the bench runs on the source host,
that machine has to accept an ssh connection from itself, without a prompt.
The section on stage 31 says what has to be in place and how to check it. The
stage stands down, and says why, where it is not.

## Before you run this anywhere

**This is a genuinely destructive tool.** Read this whole section first.

- It repeatedly runs `-reinit` against the target replica: undefines the
  target domain, deletes its disk file(s), and does a fresh full sync.
  Every time Stage 1 runs a new transport scenario, and every time Stage 2
  heals after a tamper test, this happens again.
- It deliberately corrupts a few KiB of the target replica's disk file
  (via `qemu-io`) to test `-verify`'s mismatch detection, then heals it
  with a full `-reinit` resync immediately after. A script bug, a killed
  SSH session, or an interrupted run partway through Stage 2 could leave
  the target replica genuinely corrupted until the next successful sync.
- It deliberately removes the target domain's own vmsync
  metadata block (`virsh metadata ... --remove --config`) to induce
  genuine, repeatable checkpoint-chain-inconsistency failures for
  `-reinit-after-failures` testing. This is real target-side state churn,
  not a no-op -- the stage's own final successful trigger run overwrites
  it with fresh, consistent metadata, but an interrupted run partway
  through could leave the target's metadata missing until the next
  successful sync.
- Stage 4 creates a real, live external disk-only snapshot on the
  **source** domain (`virsh snapshot-create-as ... --disk-only --atomic`),
  then removes it with a live `blockcommit --active --pivot`. This is the
  one stage that touches the source rather than just the target — see its
  own section below before running it against anything you care about.
- Stage 4 also carries sub-test 4e, on by default and disabled with
  `BENCH_BITMAP_CHAIN_PROBE=no`, which checks that a checkpoint's dirty
  bitmap survives intact when its layer leaves the backing chain — the one
  snapshot hazard the rest of the stage cannot reach, because it only
  appears once the bitmap's layer is *gone* rather
  than merely pushed down the chain. It runs on a **throwaway domain it
  defines and destroys on the source hypervisor** (`vmsync-bench-bmprobe`,
  a 128 MiB paused guest on its own 64 MiB disk beside the source's
  images), never on the bench source domain: the only reliable way to drop
  a layer out of a live chain is `blockpull`, which leaves the domain
  running on the overlay for good, and that is exactly the state stage 4's
  own cleanup treats as damage — so the damage is done to a domain nobody
  needs afterwards, and the probe destroys it either way.

  What it asserts is **not** that libvirt refuses such a backup — libvirt is
  specified to *merge*, not refuse, unioning every removed layer's fragment
  into the surviving image on block-pull completion. The probe writes a
  known range before the snapshot and another after it, flattens the chain,
  and requires the surviving bitmap to still account for **both**. A total
  that shrank would mean the next incremental succeeds while silently
  omitting the pre-snapshot write, which is the only version of this hazard
  that matters and the only one with no error for vmsync to catch.

  It injects those writes with `qemu-monitor-command --hmp qemu-io`, which
  taints the throwaway domain; the bench source is never touched. Without
  the writes the bitmap stays empty and the sub-test cannot tell a working
  merge from a broken one, so a host where the injection or the bitmap read
  does not work reports **SKIP**, never a verdict. The same applies to the
  control: the incremental is first run with the chain intact and must be
  accepted, because "backup-begin failed" on its own is also what a request
  this libvirt will not accept looks like.
- **The target domain must be shut off for the entire run, and stays that
  way throughout.** The harness never starts it. This is also what makes
  tampering it safe — nothing else has the file open at the time.
- Stage 5 (opt-in, not run by default — see below) deliberately makes
  vmsync fail: 5a defines a throwaway domain on the target to force a UUID
  collision, and 5b runs one sync with `-test=failure-define` so the target
  redefine is rejected and the rollback can be checked. Neither touches
  host-level networking, and neither is more destructive to the replica
  than `-reinit` already is — but they are failure injection rather than
  measurement, so they only belong on the same disposable test host
  everything else here already requires.
- Stage 16 (opt-in, not run by default — see below) deliberately **kills a
  rebuild part-way through**, with `-test=die-writing-base`, and leaves the
  target holding a half-written replica on purpose. It then promotes that
  replica with `-force-promote`, puts the complete copy back from the
  `.vmsync-replaced-<unixtime>` files, promotes again, and rebuilds. It then
  kills two more rebuilds, the first of which **deletes** the replica it
  replaces, and rebuilds once more. The role
  goes back after each promotion and an `EXIT` trap does the same on a die or a
  Ctrl+C — but a `kill -9` leaves the target `promoted`, and a promoted target
  refuses **every** sync in the estate until somebody runs
  `-update-role target` on it.

**Point this at a disposable, dedicated test VM.** Never at a real,
in-use replication pair. `bench.sh` refuses to run for real (as opposed to
`--dry-run`) until `bench.conf`'s `I_UNDERSTAND_THIS_IS_DESTRUCTIVE` is set
to `yes` — that gate exists specifically so this can't be run by accident.

## Setup

```bash
cd contrib/bench
chmod +x bench.sh
cp bench.conf.example bench.conf
$EDITOR bench.conf
```

Fill in `bench.conf`: the `vmsync` binary path, source/target libvirt URIs
and hostnames, the test VM's domain name, SSH credentials, and the disk
device/offset to use for tamper testing. Every field is commented in
`bench.conf.example`.

Prerequisites on the machine running `bench.sh` (not necessarily the
source/target hosts themselves): `virsh`, `xmllint` (from `libxml2-utils`
or `libxml2`), `ssh`, `awk`. On the **target** host specifically:
`qemu-io` (part of `qemu-utils`, already required alongside `qemu-nbd` for
vmsync itself to work at all).

## Running it

```bash
./bench.sh --dry-run          # print every vmsync command line, touch nothing
./bench.sh                    # the defaults: Stage 1, then 2, 3, 4, then 17, then 9
./bench.sh --only 'compress-zstd-*'   # Stage 1 only, matching scenarios
./bench.sh --stages verify       # 2  just the verify+tamper tests
./bench.sh --stages snapshot     # 4  just the external-snapshot lifecycle test
./bench.sh --stages define       # 5  opt-in: deliberate DefineDomain failures
./bench.sh --stages failover     # 6  opt-in: the DR path — promotion, fencing, the way back
./bench.sh --stages fence-agent  # 7  opt-in: real agents; STOPS THE SOURCE VM, see below
./bench.sh --stages verify-long  # 8  opt-in: a 20-deep chain, then tamper and verify
./bench.sh --stages retention    # 9  just the restore-point tests
./bench.sh --stages restore      # 10 opt-in: putting a restore point back
./bench.sh --stages invert       # 11 opt-in: reversing a pair; STOPS THE SOURCE VM
./bench.sh --stages interrupted-reinit   # 16 opt-in: kill a rebuild mid-copy, then try to promote it
./bench.sh --stages journal      # 17 the action journal beside the replica's disks
./bench.sh --stages colocated    # 18 opt-in: two target domains sharing one replica directory
./bench.sh --stages leftovers    # 19 opt-in: displaced sets reported, reclaimed only when asked
./bench.sh --stages reinit-order # 20 opt-in: a refused reinit destroyed nothing; STARTS THE TARGET (paused)
./bench.sh --stages lock-lease   # 21 opt-in: a dead driver must not keep the target's run lock
./bench.sh --stages redefine-probe # 22 PROBE: can libvirt clear an orphaned bitmap on a live domain?
./bench.sh --stages reinit-orphan  # 23 does -reinit actually clear one?
./bench.sh --stages source-job     # 30 opt-in: vmsync only aborts its own backup job
./bench.sh --stages relay-keepalive # 31 opt-in: the source relay is still there for the verify
./bench.sh --stages frozen-start    # 32 opt-in: a guest is frozen for the start of its backup, and no longer
./bench.sh --stages stop-signal     # 33 opt-in: a stop signal ends a run through its cleanup
```

Stages 2, 3, 4, 9, 10 and 11 each run their own baseline `-reinit` full
sync before anything else, so none of them actually depend on Stage 1 (or
any prior sync) having run first — each is safe to run standalone via
`--stages`. This matters for more than just the "full vs incremental"
distinction in their own pass/fail checks: Stage 3 specifically needs a
target domain that already exists, since `-reinit-after-failures`'s
counter lives in the target's own domain metadata and vmsync treats
recording a failure against a target that doesn't exist yet as a no-op
(nothing to record against) — without its own baseline, every induced
failure in `--stages=reinit` run in isolation would silently fail to
persist, and the counter would never reach its threshold. Stage 5 is the
same way (its own baseline first) but is never included by the default
`--stages` value — see its own section below and pass it explicitly.

Results land in `results/<run-id>/`: `results.csv` (machine-readable),
`report.md` (the human-readable summary, also printed at the end),
`logs/*.log` (full stdout+stderr per run), `prom/*.prom` (the raw
`-prometheus-textfile` output per run).

### Did it work?

Each stage prints its own verdict as a banner the moment it finishes, and
the run ends with an overall one — after the report, which is long:

```
[…] ============================================================
[…]   BENCH RESULT: FAIL
[…] ============================================================
    matrix       PASS     1170 vmsync runs, all exited 0
    failover     FAIL     4 of 21 checks failed
    fence-agent  SKIPPED  binaries unset
[…] ============================================================
```

The same table heads `report.md`, so a skim reaches the outcome rather than
inferring it from the tables below.

**The exit status means something**, so this can be driven by something that
acts on the answer:

| exit | meaning |
| --- | --- |
| `0` | every stage that ran passed |
| `1` | a stage failed — or, in a real run, *nothing was verified*: stages were asked for and every one of them skipped, which is usually a config problem |
| `1` | a `die`: a fatal precondition, before any stage could run |

`--dry-run` verifies nothing by design and exits `0`.

A stage's verdict comes from `results.csv` rather than from each stage
remembering to report one: every stage but the matrix records `PASS`/`FAIL`/
`SKIP` per assertion in the notes column, and the matrix — which has no
assertions, only timings — fails if any `vmsync` exited non-zero.

### Tracing a run

`bash -x ./bench.sh …` works, but the trace does **not** go to your terminal —
the harness moves it to `/tmp/vmsync-bench-xtrace.<pid>` and says so on the
first line. That is not tidiness. This harness folds a `virsh` command's stderr
into its stdout on purpose, so that a failure's own text reaches `$VIRSH_ERR`
instead of arriving as a bare "cannot query state" (`lib/common.sh`,
`dom_state`). `xtrace` also writes to stderr, and inside those command
substitutions the two meet: the trace lands in the captured **value**.
`dom_state` then returns a transcript of itself rather than `shut off`, and the
preflight refuses with

```
FATAL: target domain 'web01' is '+++localuri=qemu+ssh://…domstate…shutoff',
       expected 'shut off' -- refusing to continue.
```

against a domain that was perfectly healthy. Every helper following that
documented pattern has the same exposure, so there is nothing to fix locally —
only a trace that does not route through fd 2.

If you would rather choose the destination, do it yourself and the harness
leaves you alone:

```bash
exec 9>/var/tmp/bench.trace; BASH_XTRACEFD=9 bash -x ./bench.sh --stages ignore-disk
```

`./selftest.sh` asserts that `bash -x` still works and still says where the
trace went.

## Transport: every stage but the matrix

Every stage **except Stage 1** adds `-compress` to its syncs, via
`BENCH_SYNC_ARGS` in `bench.conf`.

Stage 1 is the one stage measuring transport, so it chooses its own from
`scenarios.conf` and is never given these. Every other stage copies a disk
only so there is something real to tamper with, reinit, snapshot, promote or
fence — the transport is incidental, and the fastest way across the wire is
simply the least waiting. On a link that is the bottleneck (a saturated 1GbE
reads as roughly 110 MB/s in `results.csv`) that is most of their runtime,
and Stage 6 alone does three full copies.

It does not change what those stages test. vmsync's port allocator handles
*"whichever combination of `-compress`/`-netbuffer`/`-verify` is active"* by
design, reserving 4N target ports when both are on, so the verify modes
compose with the bridge rather than working around it. Stage 3 already
passed `-compress` unconditionally before this was a setting.

`-compress` needs `vmsync-bridge-helper` on the **target** host, and a
**writable bridge state directory** there — `/run/vmsync-bridge`, which is a
compile-time constant (`pkg/nbdbridge/remote.go`) with no flag to relocate it,
so on a rig where `/run` is root-owned it needs a `tmpfiles.d` line exactly
like `/run/vmsync-locks` does. Without either, every affected stage fails at
its baseline — and says so, naming this setting. Set `BENCH_SYNC_ARGS=""` to
turn it off, or to any vmsync transport flags
(`"-compress=zstd -compress-level 3"`, `"-compress -netbuffer 128k,1G"`).

**Setting `BENCH_SYNC_ARGS` REPLACES the `-compress` default rather than
adding to it.** A rig that has to set it for other reasons — and a
`qemu:///session` rig must, for `-target-disk-owner=off` alone — silently
stops compressing. Every run now states the transport it is actually using in
one line at preflight, including on a `--dry-run`, because the flags appear in
every logged command line and an absence there is not something a reader
notices.

## What this does and does not control

**Stage 1 (transport matrix)** times a full sync (`-reinit`) followed
immediately by one incremental sync, for the full cross-product of every
value in `scenarios.conf`'s four `[compress]`/`[netbuffer]`/`[use_ssh]`/
`[iodepth]` sections, so you get both numbers under directly comparable
conditions for every combination. `scenarios.conf` is not a flat list of
rows — with the shipped defaults (s2 x3 levels + zstd at every odd level
1-19 + "off", 7 netbuffer settings, 2 `-use-ssh` values, 3 `-io-depth`
values) that cross product is 588 cells, minus the handful the harness
itself skips as meaningless (`-use-ssh` alone with no bridge active is a
documented no-op) — **585 combinations, 1170 full `vmsync` invocations**.
`bench.sh` prints the exact count (and `N/total` progress) before Stage 1
starts. Trim any of the four sections down if that's more than you
actually want to wait for — each row of the product is a full, real disk
copy. The exact format is documented at the top of `scenarios.conf`.

The incremental sync's timing reflects **whatever real drift accumulated
on the source VM** since the preceding full sync — the harness
deliberately does not fabricate synthetic writes on the source to force a
reproducible incremental size. This means incremental numbers will vary
run to run depending on real guest activity, which is realistic but not
perfectly controlled; if you need a fixed, reproducible incremental
workload, write a known amount of data from inside the guest yourself
between runs.

Stage 1 passes **`-no-checksum`** on every cell. The pre-commit integrity
check is on by default whenever a matching `vmsync-bridge-helper` is on the
target — which, on any host this matrix can run on, is always, since the
compressed cells need that same binary. Left enabled it would add a
`qemu-nbd` start, a local read of every written byte on the target, a hash
and a stop to each of the stage's invocations: enough to inflate a `-reinit`
cell by roughly a disk-sized target read, and to mix the cost of an integrity
check into numbers whose whole purpose is comparing *transport* settings
against each other and against previous runs of this same matrix. The check
gets its own stage instead (see Stage 13).

**Stage 2 (verify + tamper)** runs *four* sub-tests, not three, because two
different protections are involved and conflating them is how this stage
spent a long time reporting `PASS` without ever exercising `-verify` at all.

`vmsync` refuses an incremental sync when the target file's mtime is newer
than the last recorded sync (`"Target file on system is newer"` in
`cmd/vmsync/main.go`), and that check fires *early* — before the checkpoint
is created, long before any compare. `qemu-io` tampering bumps the mtime, so
the tamper sync used to die at that guard, and the harness scored its
non-zero exit as "`-verify` detected the mismatch". It had not; it had never
run.

The two checks cover disjoint threats, so both are now tested by name:

- **`verify-guard`** tampers and leaves the mtime alone, asserting the guard
  refuses the sync *and* that no verification metric was emitted. That is
  the "somebody wrote to the replica through the filesystem" case.
- **`verify-fast` / `verify-full` / `verify-qemu-img`** each tamper, restore
  the original mtime, and assert the compare ran and reported a mismatch.
  That is the "contents diverged with nothing visible at the filesystem
  layer" case — a bad sector, a silent write error, a scrub miscompare.
  **Bit rot does not touch mtime**, so restoring it is not a way around the
  guard; it is the only way to construct the scenario `-verify` exists for.
  Each gets its own tamper at its own random offset, so repeated runs sample
  the disk broadly.
- **`verify-fast-bytes`** and **`verify-full-bytes`** repeat `fast` and `full`
  with `-no-checksum`, because `-verify=fast`/`full` now have **two**
  implementations behind them. When a matching helper is on the target the
  digest exchange runs (vmsync hashes the source, the helper hashes the
  target, only digests cross the wire); with `-no-checksum` the original byte
  comparators `CompareTCP`/`CompareTCPCollect` run instead. Since
  `bench_sync` passes `-compress`, the loop above always reaches the digest
  path — so without these two the byte comparators would be exercised by
  nothing at all. `qemu-img` is deliberately not repeated: it shells out to a
  separate implementation and is unaffected by checksumming either way, so a
  second run would spend a tamper cycle testing the same code twice.
- **`verify-cross`** tampers **once** and asks all three modes about that
  same corrupted replica, asserting they agree. This is the one that tests
  the comparator rather than the modes: `fast` and `full` read through
  vmsync's own code, which skips ranges both sides report as
  `NBD_STATE_ZERO`, while `qemu-img` reads every byte in an implementation
  vmsync did not write. `qemu-img` is therefore an *oracle* for that skip
  logic — but only when all three are asked about identical bytes, which the
  per-mode loop above deliberately does not do. `fast`/`full` reporting clean
  while `qemu-img` reports a mismatch means the skip is dropping real
  differences: a verify that passes over corruption, which is worse than no
  verify at all.
- **`verify-oracle`** is the other half: after the heal, an independent
  full-image `qemu-img` comparison of a freshly resynced replica, asserting
  it is clean. Catches a copy path producing a subtly wrong replica in a
  region vmsync's own verify happens to skip — where both halves of vmsync
  would agree the replica is fine and only an outside reader would notice.

The verify sub-tests key on `vmsync_verification_state`, which vmsync emits
only for a run that actually reached its compare. Its *presence* answers
"did this test test anything" and its *value* answers "what did it find" —
a distinction an exit code cannot make.

All three modes run against an
identically-configured baseline sync, so they are directly comparable
to each other regardless of whatever Stage 1 scenario ran last — see
[Transport](#transport-every-stage-but-the-matrix) for what that
configuration is. There is no
mode-specific caveat here any more. All three modes compare the target
against the same frozen source snapshot the copy read from, so a reported
difference cannot be explained away by guest activity and no mode discards
one. A tamper that goes undetected is a real miss, whichever mode was
running.

(This paragraph used to carry a long warning about `-verify=full`
reconciling mismatches against a dirty bitmap and legitimately reporting
nothing if the guest rewrote the tampered region. That reconciliation is
gone, along with the mode name.)

### Where the corruption goes

By default (`TAMPER_MODE=random`) every tamper picks its own offset and
length, drawn from `TAMPER_BAND_START`/`TAMPER_BAND_END` and
`TAMPER_LENGTH_MIN`/`TAMPER_LENGTH_MAX`. A single hand-picked offset only
ever proves that *that* offset is detectable; varying it finds boundary
cases in the mismatch scanner and offsets whose detection depends on where
they fall.

That is only useful because it is **reproducible**. The draw is seeded from
`TAMPER_SEED`, which defaults to the run id, is logged at startup, and is
repeated in every failure message. Re-run with `TAMPER_SEED=<that value>`
and the whole sequence of corruptions repeats byte for byte. The seed is
hashed with `md5sum` rather than using `$RANDOM` or `awk`'s `srand()`,
neither of which is reproducible across hosts or implementations — and a
failure you cannot replay is one you cannot investigate.

`TAMPER_LENGTH_MIN` defaults to 64KiB. The hard part of that floor is
arithmetic: vmsync reports mismatches at a 4096-byte granularity, so
anything smaller is indistinguishable from a 4KiB tamper and buys no
coverage.

The 64KiB figure itself is now convention rather than necessity. It came
from the dirty-bitmap reconciliation `-verify=full` used to do, which
discarded a reported range that overlapped anything the guest had written,
at qemu's default 64KiB bitmap granularity — so a smaller tamper could be
swallowed whole. No mode reconciles against a bitmap any more. The floor
stays because corruption at bitmap granularity is the more realistic shape
to test, not because a smaller tamper would be missed.

Set `TAMPER_MODE=fixed` to go back to a single `TAMPER_OFFSET`/`TAMPER_LENGTH`.

**Stage 3 (`-reinit-after-failures`)** first runs its own baseline full
sync, then removes the target domain's own vmsync metadata
block (`virsh metadata ... --remove --config`) to induce `N` genuine,
repeatable incremental-sync failures -- the same
`unverifiableCheckpointMetadataError` a real target would hit if it were
manually redefined, restored from an old XML, or otherwise lost vmsync's
own bookkeeping (see `pkg/libvirtsync`/`cmd/vmsync/main.go`). The source
domain is never touched and stays real throughout -- this is a deliberate
choice over e.g. pointing at a nonexistent source domain, since a missing
source says nothing about whether the incremental-sync trust mechanism
itself is working. After `N` induced failures, a final run with
`-reinit-after-failures=N` is expected to force a full resync instead of
the incremental one it would otherwise attempt, which also overwrites the
target's metadata with a fresh, consistent value.

It then asks the same of a pair with **no target VM**, which is what a first
sync leaves when it fails: the count lives in the target VM's metadata, so
nothing is ever counted there. The stage undefines the target VM under a
working replica, checks that a plain sync is refused, and that one with
`-reinit-after-failures` rebuilds and defines the VM again.

**Stage 4 (external snapshot lifecycle)** confirms sync+verify keep
working correctly across the one scenario vmsync itself has special-cased
handling for: an external, disk-only snapshot sitting on top of the
source disk. Unlike every other stage, this one requires the **source**
domain to be running (removing an external snapshot via a live
`blockcommit --active --pivot` is itself a running-domain operation, and
it's also vmsync's own realistic use case of replicating a live VM) — it
refuses to run, with a clear message, against a source that isn't.

It also refuses to run against a source disk that is not already **flat**,
recorded as the `ext-snapshot/precondition` row. Its cleanup step runs
`blockcommit --active --pivot` with neither `--base` nor `--top`, so `base`
defaults to the bottom of the chain: everything is committed into the base
image and the domain pivots there. Against the single overlay this stage
creates itself that is exactly the intended behaviour; against a chain
somebody else created it would flatten their snapshot structure with no
undo. So the stage aborts, without touching anything, when the source disk
already has a backing chain, when the source is currently running on a
leftover `vmsync-bench-extsnap-*` overlay (an earlier stage 4 that died
between `snapshot-create-as` and `blockcommit`), or when stale bench
snapshot metadata is still registered on the domain. Each case prints the
exact `virsh` command that resolves it.

Leftover overlay **files** are only reported, never removed: once those
checks have established the live disk is flat, nothing in the source
domain's chain references them. They are still named in the warning,
because the overlay filename is derived from the bench PID and a recycled
PID would make `snapshot-create-as` collide with one — and because the
stage's own cleanup deletes only the overlay it created, rather than
guessing at ownership of files on a shared host. Clear them by hand:

```bash
rm -f /path/to/images/*.vmsync-bench-extsnap-*
```

The sequence is: a baseline full sync (`-reinit`); create a real external
disk-only snapshot on the source (`virsh snapshot-create-as
--disk-only --atomic`); sync+verify while it exists, checking three
things — the sync/verify itself still succeeds, vmsync actually saw the
snapshot (`vmsync_external_snapshot_count` is non-zero, which is what
proves the snapshot took effect on the disk being synced), and the target
disk's resolved path did not drift while the snapshot was present; then
remove the snapshot for real (`blockcommit --active --pivot --wait`,
followed by `snapshot-delete --metadata` and removing the now-orphaned
overlay file); then sync+verify once more, checking that the checkpoint
chain actually resumes advancing rather than staying stuck in the
tolerant-but-not-advancing state.

Two more phases then test what `-ignore-external-snapshot` and the metric
see, which is the disk and not libvirt's list of snapshots. Each takes its own
snapshot of the same disk and leaves the source flat, with no record:

| phase | the source | what vmsync has to do |
| --- | --- | --- |
| 4f | on a snapshot taken with `--no-metadata`: an overlay libvirt has no record of | with the flag, skip and leave the replica's `last_checkpoint` alone; without it, sync on top, count the disk in `vmsync_external_snapshot_count` and say so in a WARNING; after `blockcommit` merged it back, go on incrementally |
| 4g | flat again after a `blockcommit`, with the merged snapshot's record still in libvirt | with the flag, sync incrementally all the same |

A vmsync that counts libvirt's records fails four of these: it syncs on top of
the 4f snapshot under the flag, reports no disk and no warning for it, and
skips the 4g run for as long as the record stays.

Whether libvirt refuses to create a checkpoint while an external snapshot
exists is **version-dependent** — newer libvirt/qemu pairs allow it. So
the during-snapshot run reports which happened rather than requiring one:
if the checkpoint was blocked, it confirms vmsync's tolerance path handled
it (see `IsCheckpointBlockedBySnapshot` in `pkg/libvirtsync`); if libvirt
permitted it, the chain simply advanced normally and the tolerance path
was not needed. Both are a PASS. An earlier version of this stage demanded
the tolerance log line and reported a healthy run on a permissive libvirt
as a failure. A `blockcommit` failure here is treated
as fatal rather than merely healed and retried (unlike Stage 2's tamper
tests) — it can leave the source domain's own disk chain inconsistent,
and the harness stops immediately with instructions to inspect it by hand
via `virsh blockjob` before doing anything else.

**Stage 5 (`DefineDomain` redefine/rollback, opt-in — pass `--stages
...,define` explicitly)** exercises `libvirtsync.DefineDomain`, the sole
place vmsync ever undefines or redefines the target domain (a fix earlier
in this project's own life removed `-reinit`'s own early undefine
specifically so this function's capture-XML/undefine/redefine/
rollback-on-failure sequence would be the only thing relied on) — and,
before this stage existed, nothing exercised it end to end. Its sub-tests:

- **5a** defines a throwaway domain on the target that deliberately reuses
  the source domain's UUID, then runs a real sync — this reliably
  reproduces libvirt's own "already defined with uuid" error and forces
  vmsync's documented stripped-UUID retry to actually run, checked by
  confirming the target's UUID changed (proof the retry executed) and the
  sync still succeeded overall. The throwaway domain is undefined again
  afterward either way.
- **5b** runs one `-reinit` sync with `-test=failure-define`, vmsync's own
  fault-injection flag. That corrupts the document handed to
  `DomainDefineXML`, so libvirt genuinely refuses the redefine and the
  rollback runs against the state a real rejection leaves behind — rather
  than short-circuiting the call, which would only prove the rollback
  closure compiles. The stage then checks that the run failed, that vmsync
  logged restoring the previous definition, and that the target's
  definition (`virsh dumpxml --inactive`) is byte-identical to what it was
  before — **with the `<metadata>` element excluded from that comparison**.

  That last check is the one that matters: a replica defined from a
  half-restored document is one that boots wrong on the day it is promoted.

  **Why metadata is excluded.** vmsync records `replica_written_at` on the
  target after the copy and *before* `DefineDomain` runs, deliberately: that
  field exists so a run which wrote bytes and then failed still says so,
  which is what keeps the next run's out-of-band-write check from wedging.
  So on a `-test=failure-define` run the target's metadata legitimately
  differs from a snapshot taken outside vmsync, and the rollback correctly
  restores the state that includes it. Comparing the raw dumps therefore made
  5b a *guaranteed* false failure from the moment that field was added — the
  rollback was right and the assertion was comparing against a document that
  had already, deliberately, ceased to exist. What 5b asserts now is the
  domain **definition**: disks, devices, uuid, name — the things a promoted
  replica actually boots from. When a difference does survive the strip, both
  documents are written to `logs/define-rollback.xml-{before,after}` and the
  diff is printed, rather than the old advice to "diff the two dumps by hand"
  with nothing on disk to diff.

- **5c** is the other half of that exclusion, and exists so it cannot become
  a blind spot. "Not part of 5b's comparison" must not mean "not tested": the
  point of the rollback is that a failed redefine leaves the replica as
  usable as it was, and a replica whose vmsync metadata was wiped is **not**
  usable — the next sync cannot find its checkpoint, and a promotion has no
  record of what the domain is or what it was replicating.

  It runs inside 5b's window, between the failed redefine and 5b's healing
  resync (which would otherwise rewrite the metadata before anything could
  look at it), and asserts four things in the order their failures would
  matter:

  1. a vmsync metadata block still exists at all;
  2. every unconditionally-set field is still present
     (`last_checkpoint`, `last_sync_timestamp`, `failure_count`,
     `replica_source`, `checkpoint_at`);
  3. those fields are **unchanged** — the sharp one, since they are written
     *through* `DefineDomain`, so a committed change would mean the injected
     failure was not atomic;
  4. `replica_written_at` is **present**, and is allowed to differ. A new
     value is the correct outcome; its absence is the bug.

  The required-field list is a literal in `bench.sh`, not derived from
  vmsync's output — deriving both sides from one source would prove nothing,
  and a field dropped from vmsync without being dropped here is exactly what
  should fail. Conditional fields (`replication_role`,
  `source_stopped_at_sync`) are deliberately not required, since each is set
  or removed depending on the run.

  If the baseline sync left no metadata to begin with, 5c reports `SKIP`
  rather than passing vacuously against two empty snapshots.

- **5d** takes an external snapshot (`--disk-only`) of the **replica**, which
  is the bench's own, and never of the source. `DefineDomain` refuses a target
  that has a snapshot, and it runs last, so a vmsync that only asks there
  copies and commits before every failure, and with `-reinit` sets the replica
  aside and copies the whole VM first. An external snapshot is the kind nothing
  else catches: it leaves the replica's disk file alone, so the out-of-band
  write check has nothing to see.

  | check | what the answer decides |
  | --- | --- |
  | **a sync is refused before it copies anything** | the refusal names the snapshot and no backup job was started |
  | and the source's checkpoint chain did not move | a run that got as far as its checkpoint leaves one more on the source for the next run to undo |
  | and the refusal is not counted as a failure | run with `-reinit-after-failures=1`: counted, the next run is a forced rebuild the same snapshot refuses |
  | **a `-reinit` is refused too, with nothing set aside** | no `.vmsync-replaced-*` file appears and `replica_incomplete` stays unset. A rebuild that fails at the redefine has already displaced the replica |
  | **`-force-clean` removes the replica with its snapshot and rebuilds it** | the one verb that clears this state |
  | and names the overlay it leaves on the target | the definition it removes was the only thing pointing at that file |
  | and the next sync is incremental | the pair is whole again |

  The stage deletes the overlay files on its way out, and the snapshot's record
  too if a check stood down before `-force-clean` could remove it.

  **Why fault injection rather than breaking something externally.** 5b
  used to watch the log for the undefine and then cut the target's SSH with
  an `iptables` rule. It could never work. The window between the undefine
  and the redefine holds no I/O at all — it is a few milliseconds of
  in-memory XML editing — while the harness needed a poll interval plus a
  fresh SSH handshake to get its rule in place. And landing it would have
  been worse, because the rollback restores over the *same* libvirt
  connection the disruption severs, so a perfect hit would have destroyed
  the recovery it was testing. It could also report the opposite of the
  truth: a rule landing slightly early killed the *undefine* instead, which
  returns before the rollback closure is even built, leaving a non-zero
  exit and an unchanged definition — indistinguishable from a successful
  rollback, and scored as PASS.

  `DEFINE_ROLLBACK_WAIT_SECONDS` is no longer used and can be removed from
  `bench.conf`.

**Stage 6 (failover)** covers the DR path — promotion, the fence a
promotion arms, and the role change that undoes both — which had no
real-life coverage at all before it existed. Opt in with `--stages
...,failover`.

It is deliberately **power-neutral and direction-neutral**: it never stops
a domain and never reverses a pair. The sequence is baseline `-reinit` →
promote → inspect → arm a fence → inspect → demote to `paused` →
`-release-promotion` → `-update-role=target` → sync again, ending exactly where
it started. What it asserts:

- a promotion records `role=promoted`, a timestamp, and a `promoted_from`
  matching the `replica_source` the sync itself wrote — which also catches
  a real regression directly, since that field was once written as
  `127.0.0.1:<vm>`, a name that identifies every host and therefore none;
- **a promotion with no `-fence-source` arms nothing at all.** This is the
  single most important safety property in the fencing design: a DR drill
  is a promotion too, and one that authorised stopping production would be
  worse than the split brain it was rehearsing for;
- a promoted target **refuses to be synced into** — the backstop under
  everything else;
- `-read-fence` reports the peer's role and, once armed, the fence's id and
  who it names, read from the other host exactly as a displaced source
  would read it;
- an **unreachable** peer reports `reachable=false` and still exits 0.
  Silence must never read as "no fence is armed": a partition is precisely
  when a promotion is most likely to have happened and least likely to be
  visible;
- a fence can be armed on an **already-promoted** domain without rewriting
  the original promotion record — the recovery path for "promoted, then
  noticed the old source is still serving";
- `-shutdown-domain` **refuses a remote libvirt URI**, which is what keeps
  a failover working when the other site is unreachable;
- a promotion records **`last_promoted_at`** as well, from the same clock
  reading as `promoted_at` so the two cannot disagree — the durable half of the
  record, and the only one that will still be there after the role changes;
- **the whole way back, in order, with the refusals and the recovery both
  asserted.** A gate proven only by its refusals is a gate that might be a
  lockout, so every step checks both directions:
  1. `-release-promotion` **refuses** a domain still marked `promoted` — a
     demotion re-records the trace, so releasing first would be a silent no-op;
  2. `-update-role=paused` succeeds and **keeps** `last_promoted_at` while
     taking `promoted_at` and the fence. This is the assertion the whole of
     CI-09 rests on: `paused` is what a clean shutdown records, and before the
     trace existed that one command left the copy that had been serving
     production looking like an ordinary idle replica;
  3. `-update-role=target` is **refused** while the trace stands — the act
     every unattended path is behind;
  4. `-release-promotion` succeeds on the demoted copy and clears it;
  5. `-update-role=target` then succeeds, the fence and the promotion record
     are still gone, the released record does **not** come back, and
     replication actually resumes.

It also checks **who owns the target's disks**, which is the check that
would have caught the bug the ownership handling was written for: vmsync
creates those files by running `qemu-img` over SSH, so they belong to that
SSH user — root — while qemu runs as `qemu` or `libvirt-qemu` and cannot
open a root-owned disk. That surfaces during a failover, on the copy meant
to take over.

The stage works out what the target host *should* use by looking for a
`qemu` or `libvirt-qemu` account itself, rather than reading it back out of
vmsync's log — a test that asks the thing under test what the right answer
is passes just as happily when both are wrong together. Then:

- a **fresh** sync leaves the disk owned by that user (and, stated
  separately because it is the bug's specific signature, *not* by root);
- **`-reinit` preserves** the ownership it replaces. This is the sharper
  half: reinit renames the correctly-owned disk aside and creates a fresh
  root-owned one, silently turning a bootable replica into one qemu cannot
  open;
- an explicit **`-target-disk-owner` overrides** what was preserved.

Each property only happens when a disk file is created from scratch, so
this costs **two extra full copies** on top of the stage's own baseline --
see [Transport](#transport-every-stage-but-the-matrix) for why that is
cheaper than it sounds.
The sentinel it uses is the disk's *group*, set to `root` while leaving the
owning user alone — deliberately harmless, so the disk stays openable
throughout and an interrupted run never leaves an unbootable replica. If
the target host has neither account, the ownership checks skip: there is no
way to say what the right answer would be.

It needs **`TARGET_VMSYNC_BIN`** in `bench.conf`: `-promote` and
`-update-role` refuse a remote URI by design, so they must run on the
target host over SSH rather than being driven from here like every other
stage. Without that setting the stage skips with a message rather than
failing.

Why it is opt-in rather than default: it promotes a real replica, and a
target left `promoted` refuses **every** later sync in the estate — not just
this harness's — until somebody clears it. That is a worse thing to leave
behind than any other stage does, even though nothing here is more
destructive to the target than `-reinit` already is.

Three things keep that from happening. The stage puts the target back itself;
an `EXIT` trap does the same on a `die` or a Ctrl+C; and if the way back does
not take, it says so loudly and prints the exact command:

```bash
vmsync -update-role target -target-uri qemu:///system -target-domain <vm>   # on the target host
```

Both this stage and Stage 7 also **wipe vmsync's metadata off the domains
they are about to use** before starting, so a run left half-finished by a
`kill -9` does not block the next one. Stage 7 does the source too, since it
is the one that fences.

That reset goes through `virsh`, not `vmsync -update-role`, and the
distinction matters: a harness that resets state through the code it is
testing cannot recover when that code is broken. When writing metadata
failed outright, `-update-role` failed with it, every run left the target
`promoted`, and the *next* run then failed at its baseline for reasons that
said nothing about the real fault. `virsh` talks to libvirt directly and has
no such dependency. If the reset does not take, the stage still skips with
the manual command rather than failing three minutes into a copy.

Wiping the whole block rather than just the role is deliberate: these stages
`-reinit` the target immediately so nothing in it is worth keeping, it sweeps
up anything an interrupted run or a hand-run `virsh metadata --set` left
behind, and it makes the stage's own *"the sync recorded a `replica_source`"*
assertion prove the sync wrote it rather than that it was already there.

**Stage 7 (fence-agent)** is the other half: Stage 6 proves the fence
*token* is written and readable, this proves it is **acted on**. A real
`vmsync-agent` runs on the source host, reads the token from the promoted
peer's own libvirt, and shuts its copy down. Opt in with `--stages
...,fence-agent`.

> **This stage stops the source VM.** Every other stage deliberately leaves
> the source's power state alone. This one cannot: a fence only ever acts on
> a *running* domain, so a fence that never fires would prove nothing. It
> restores the source afterwards — power state and both roles — and an
> `EXIT` trap does the same on a crash or a Ctrl+C, but this is a different
> class of intrusion from anything else here.

The agents run in `--standalone` mode: no control plane, no enrolment, no
credential. Their schedule entry is deliberately **disabled**, so no syncs
run and the fence still fires — which is the design property being
demonstrated, since a displaced source is very often one whose replication
was already switched off.

What it asserts:

- the fence actually **shuts the displaced source down**, within
  `FENCE_WAIT_SECONDS` (the agent sweeps once immediately at startup, so
  this mostly covers the guest's own shutdown rather than the 60s tick);
- the fenced source is left **`fenced`**, not merely stopped and not
  `paused` — without that the next sync would start replicating it again,
  and `paused` would say an operator chose this. Waited for, up to
  `FENCE_ROLE_WAIT_SECONDS`: vmsync records the role only after its own
  wait for the shutdown returns, so the domain going shut off is not the
  moment to read it;
- the agent recorded the fence in its **durable ledger** (`fences.json`)
  with state `done`, which is what makes a fence single-use and would stop
  a second attempt on the next sweep;
- with `TARGET_AGENT_BIN` set, an agent on the target host **does not fence
  the promoted copy**. A fence sweep must skip anything whose role is not
  `source`, and a bug there would stop the copy that just took over.

**7g — a live promoted copy cannot be relabelled out from under itself.** This is
the only place on the harness where a promoted domain is actually *running* and
carrying an armed fence, which makes it the only place that guard can be
exercised at all: the engine reads the domain's runtime state, and no unit test
can reach that read. Four assertions, and the last two are why it is not just a
refusal test:

- `-update-role=paused` is **refused**. Recording a serving copy as an
  administratively paused replica is the misclick the issue is about, and the
  same write would discard the fence against the source it displaced.
- the refusal left the role **and the armed fence** untouched — a half-applied
  refusal would be worse than none.
- `-update-role=source` **is accepted**, because `source` says the same thing
  about a running copy that `promoted` does. Refusing it would close the one
  route that keeps the data, which every served-live refusal points at.
- and that transition **keeps the fence token**, because it rewrites this end
  only: the domain this copy displaced still calls itself a source, so the
  arrangement the token describes is still in force.

It puts the role back to `promoted` afterwards (which writes no promotion record
and strips nothing) because everything below it needs a promoted target.

Needs `SOURCE_AGENT_BIN` (the agent that gets fenced) and
`TARGET_VMSYNC_BIN` (to promote). `TARGET_AGENT_BIN`, `AGENT_WORK_DIR`,
`FENCE_WAIT_SECONDS`, `FENCE_LEDGER_WAIT_SECONDS` and
`FENCE_ROLE_WAIT_SECONDS` are optional — see
`bench.conf.example`. Without the two required ones the stage skips rather
than failing. When a fence does not fire, the agent's own log is at
`$AGENT_WORK_DIR/agent.log` on the source host.

If `bench.sh` runs directly on the source hypervisor itself (`SOURCE_URI`
pointing at a local `qemu:///system`, say), set `SOURCE_LOCAL=yes` in
`bench.conf` — this makes the one direct shell-out Stage 4 does against
`SOURCE_HOST` (removing the leftover overlay file after `blockcommit`)
run locally instead of over SSH, so no SSH access to the source host is
needed at all in that setup.

### Stage 8 (`verify-long`), opt-in

Every other stage verifies a replica built moments ago by a single
`-reinit`. Stage 8 builds one the way a real deployment does — twenty
incremental syncs, each carrying real guest writes — and corrupts it **part
way through**, so the copies that follow run over the damage.

Two things about the shape are deliberate.

**Each mode gets its own full chain.** Healing after a tamper has to be a
full recopy — an incremental sync re-copies only what the *source's*
dirty bitmap says changed, and the source never wrote to the corrupted
region — and that destroys the chain. So a single chain followed by several
tamper/verify attempts would test a deep chain exactly once and a one-deep
chain every time after, while reporting all of them as though they had
tested the same thing. Three modes therefore means three chains.

Each chain's baseline is `-force-clean` rather than a plain `-reinit`, and
that is a consequence of stage 14's feature rather than a preference. The
previous mode's round ends with a `-verify` that found a difference, which
records `verify_state=failed` on the target domain — and a domain carrying
that record refuses an ordinary sync *and* a plain `-reinit` alike,
deliberately, because a reinit recopies without proving the result. Nothing
short of `-force-clean` or `-verify-failure-reinit` clears it, by design.

**The corruption lands after a random copy, not after the last one.** Bit
rot does not wait for a sync window to close. Injecting it mid-chain asks a
question the end-of-chain version cannot: does the damage survive the
incremental syncs that follow it, and is it still detectable afterwards?

That opens one legitimate outcome that is neither pass nor fail. If the
guest happened to write to the same region the corruption sat in, a later
incremental copy overwrote it — correctly, by design — and there is nothing
left for `-verify` to find. Scoring that as "verify missed it" would be a
false accusation against the code under test, and it is not a rare corner:
`GUEST_DIRTY` rewrites the same file every round, so its blocks are exactly
the ones most likely to be re-copied. The harness therefore re-reads the
corrupted region immediately before verifying, and records **SKIP —
corruption healed by a later copy** when it is gone.

It needs the guest to write between copies, or the chain is twenty no-ops
against an empty dirty bitmap and the stage proves nothing. There is no
`virsh` verb for running a command inside a guest, so this goes through the
QEMU guest agent's `guest-exec` RPC. **Two separate things must hold**: the
agent must be responding — vmsync's own `FSFreeze` already needs that — *and*
`guest-exec` must not be blocked. RHEL-family packages ship
`/etc/sysconfig/qemu-ga` with `guest-exec` and `guest-file-*` in `BLOCK_RPCS`
by default, so an agent that happily freezes filesystems will still refuse to
run `dd`. The harness probes `guest-info` for this and **skips the stage**
with a message naming the file, rather than spending an hour proving that
vmsync can copy nothing twenty times.

**It waits before it probes, and that is not a nicety.** `virsh domstate`
reads `running` the instant qemu is up — tens of seconds before anything
inside the guest exists — so a stage that asks the guest straight after an
earlier stage restarted the source is interrogating a bootloader. Six stages
ask (8, 10, 12, 13, 15 and 16) and all six now wait first, bounded by
`GUEST_AGENT_TIMEOUT`. Without the wait, stages 12 and 15 skipped themselves
and stage 13 quietly dropped to full copies — losing the one assertion that
needs a real incremental while still reporting `PASS` — and all three blamed
the guest's own agent for the harness having asked too early.

The wait costs nothing when it is not needed: an agent that is already
answering replies to the first ping, and a domain whose definition carries no
`org.qemu.guest_agent` channel is answered by **one `dumpxml`** instead of by
polling a socket that cannot exist. That last part matters more than it
sounds — it is the difference between a bounded check and six stages each
burning the full timeout on a fixture that was never going to answer, which
is exactly what `npftest`'s own OS-less fixture is.

Two details that would otherwise make the chain meaningless: the write uses
`conv=fsync`, because the dirty bitmap tracks writes that reach the virtual
block device and a `dd` whose data is still in the guest's page cache leaves
it empty; and the harness polls `guest-exec-status` until the write has
exited, because `guest-exec` returns a pid immediately and the next
checkpoint would otherwise be taken mid-write. The stage asserts that the
chain actually carried data, and fails if none of the copies transferred a
byte.

Budget for it: roughly `VERIFY_LONG_MODES × (VERIFY_LONG_COPIES + 1)` syncs
plus one final heal — 64 with the defaults, four of them full resyncs. Trim
`VERIFY_LONG_MODES` to a single mode if that is too much for one sitting.

Disk space is the other budget. `REPLACED_DISK_ACTION` defaults to `delete`
here, unlike vmsync itself, which defaults to `rename`: vmsync is right to
keep the old copy, because a `-reinit` target may be a former primary whose
disks still hold everything written since the last successful sync. That
does not apply to the disposable VM this harness requires, and the aside
copies are never reaped — so on a multi-GB disk, reinitting once per verify
sub-test and four more times in Stage 8 would fill `TARGET_DISK_PATH`
partway through a run and surface as a confusing mid-stage sync failure.
Set it back to `rename` if you would rather keep every replaced copy.

### Stage 9 (`retention`), default

Covers `-retention` end to end against a real target. It skips cleanly, rather
than failing, when the target filesystem cannot reflink — the same refusal
vmsync itself gives. That clean skip is why it can be a default stage: a target
on ext4 records SKIP and the run continues, so nobody has to know in advance
whether their storage supports the feature.

It runs last of the defaults because it `-reinit`s the target several times
over.

Most of it is counting directories, but two checks earn their place:

**It measures the space a restore point actually consumed.** A restore point
that was a full byte-for-byte copy would pass every other check here — the
directory would exist, the disk would be there, it would boot. It would simply
cost a whole replica per copy instead of sharing storage with it, and nothing
would say so. So the stage reads free space (`df`, never `du` — see above)
either side of a sync and fails if taking a restore point cost more than a
tenth of the replica.

**It checks that inspecting a restore point changes nothing.** `last_checkpoint`
is read before `-list-restore-points` and `-clone-restore-point` and again
after, and must be identical. If inspecting a copy moved it, the next
incremental sync would write its delta onto the wrong baseline — which looks
like a clean sync right up until a promotion. That is the phase 1 thesis stated
as an assertion.

The rest: the interval is honoured, pruning keeps the configured count and
drops the oldest first, the sidecar records a verify state, the clone is a
readable qcow2, and an operator `-reinit` sweeps the set.

Uses `-retention=N,0` — a zero interval means every sync — so the stage does
not have to sleep for hours to prove retention works.

### Stage 10 (`restore`), opt-in

Stage 9 proves restore points get taken. Stage 10 proves one can be put back,
with `-restore-restore-point`.

It takes two restore points with real guest writes between them, so the two
genuinely differ, and then compares files byte for byte (`cmp` on the target,
never `du`-style inference) to establish that a rollback actually happened
rather than that a command exited 0.

**The check that earns the stage is the last one.** A restore rolls the
replica's contents backwards while the source's checkpoint chain marches on,
and nothing in vmsync's incremental path looks at disk content — it compares a
checkpoint *name*. A restore that failed to invalidate the target's
replication metadata would leave the next scheduled sync applying the source's
newest delta onto rolled-back data, exiting 0, with green metrics, looking
exactly like a healthy run. So the stage runs a real sync afterwards and
asserts both that it **refused** and that the restored bytes are **still on
disk** when it did.

**The role gate is checked in two halves, and the second is the interesting
one.** A restore is refused on a domain marked `promoted` — that has always been
asserted. But shutting a promoted copy down records `paused`, and the restore
gate *permits* `paused` on purpose, because rolling a paused replica back is the
ordinary reason the verb exists. So one command turned the strongest refusal in
this stage into an allowance. The stage now demotes the promoted copy to
`paused` and asserts the restore is **still refused** — by `last_promoted_at`
this time, with `-force-restore` included — then runs `-release-promotion` and
asserts it is **permitted again**, because a refusal with no way past it would
make every replica that had ever been failed over permanently unrestorable.
That last check is an assessment (no `-force-restore`) deliberately: both gates
run before the assessment prints, so it still proves the refusal has lifted,
without replacing the disks in the middle of a stage whose own restore has not
run yet.

The rest: the assessment (no `-force-restore`) changes neither the replica nor
its metadata; asked of a replica that carries the record of a copy that did
not end (`replica_incomplete`, which the stage plants for this one assessment
and takes off again), the assessment shows **that** record as already on the
replica, because a restore keeps it: the copies the restore makes of such a
replica's disks are copies of what that copy left, and a record of the
restore's own would name them as what to put back; the metadata
afterwards names the restored point's checkpoint and `checkpoint_at`, has
`source_stopped_at_sync` cleared and `replication_role=paused`; the three
fields `pkg/failover` reads as promotion evidence are all still satisfied
(clearing them would make the feature defeat its own purpose); the displaced
contents are kept and match what the replica held; and restoring consumes
neither restore point, so a first choice that turns out to be wrong can be
followed by a second.

Why it is opt-in: it is new, and it deliberately leaves the target paused
mid-stage. It clears that and heals with a `-reinit` on the way out — via
`clear_target_role`, which falls back to `virsh` if `vmsync -update-role`
itself is broken, because every later stage syncs into that target and all of
them are refused while it stays paused.

### Stage 11 (`invert`), opt-in

Nothing benched inversion before this, which is why it earns a stage: it is the
one operation that rewrites **both** ends' metadata, and each of its failure
modes leaves a pair that looks configured and cannot sync.

**The check it was written for is the disk-path one.** `-target-disk-path` names
where *this direction's* replicas go, so after an inversion the same value
points at where the new **source** keeps its disks, not the new target. Reuse it
on the reversed sync and the copy lands somewhere the new target does not keep
its disks; the domain is then redefined to match and its original disks are
orphaned — still on disk, still costing space, referenced by nothing. vmsync's
answer is to warn and name the value to use, so the stage asserts that warning:
that it fires when the two ends differ, that it names the right directory, and —
just as important — that it stays **silent** when both ends use the same
directory. A warning that always fires teaches operators to ignore it.

The rest: both roles flip; each end records the other as its new peer; the
promotion record is cleared; the old source's checkpoint chain is discarded (it
describes a chain running the other way, and a fail-back would chain onto it);
a sync in the **old** direction is refused afterwards, which is the interlock
that stops a cron job overwriting the new source with its own replica; and
re-running `-invert` on an already-inverted pair succeeds and says it had
nothing to do — that being the documented recovery from a half-applied
inversion, where one end's metadata write landed and the other's did not.

**What it deliberately does not do is run the reversed sync.** That writes into
the *source* domain's disks, which no other stage does, and it would prove
nothing the assertions above do not already establish. Everything here is
metadata and log text; the source's disks are never written.

Peer references are compared against the strings **vmsync itself wrote** during
the baseline, never rebuilt from `SOURCE_HOST`/`TARGET_HOST` — same reason Stage
6 gives: a reconstructed reference only asserts that two strings this harness
built match each other, and comparing the real ones also catches the regression
that once wrote `replica_source` as `127.0.0.1:<vm>`.

**This stage STOPS THE SOURCE VM**, like Stage 7 and for a reason that is part
of what it tests: `-invert` refuses while the old source is running, because the
inversion makes it a replication target and a running target is one scheduled
sync away from being overwritten under a live workload. vmsync will not stop a
production domain as a side effect of a metadata command, so the harness has to.
That refusal is asserted first — including that it tells the operator what to do
— and only then is the source shut down.

It shuts down **gracefully and never destroys**. If the guest does not stop
within `SOURCE_SHUTDOWN_WAIT_SECONDS` (default 90) the stage skips the rest
rather than pulling its power: Stage 6 will hard-stop a disposable replica, but
this is the one domain in the pair standing in for production, and destroying it
to run a test is the wrong trade. The EXIT trap starts it again whatever
happened — that restart runs before anything else in the cleanup, and is not
conditional on the inversion having got anywhere.

Why it is opt-in: besides stopping the source, an inversion leaves it marked as
a replication **target**, which is worse to leave behind than a promoted target
— every later stage and every scheduled run in the estate syncs *from* that
domain. The trap clears both ends' metadata and heals with a full resync, but
the risk is real enough to be asked for rather than assumed.

### Stage 13 (`checksum`), opt-in

The pre-commit integrity check hashes every chunk the copy reads, has
`vmsync-bridge-helper` hash the same ranges back off the target, and refuses
to commit an incremental sync's overlay if they disagree. It is **on by
default** whenever a matching helper is present.

That default is what makes a negative test essential rather than nice to
have: **a check that silently never fires is indistinguishable from a check
that works**, and every other stage in this harness would keep reporting
`PASS` either way.

Corrupting the data itself is not an option. The check reads the target back
between the copy and the commit, inside one vmsync process, so there is no
moment an outside tamper could land in. What *can* be substituted is the
helper — vmsync invokes it by path — so this stage installs a wrapper script
on the target that runs the real binary and then edits its reply. That
exercises the whole comparison (request, response, header check, digest
comparison, failure handling) without needing a fault injected into vmsync.

Seven sub-tests:

- **`clean`** — an ordinary incremental must report that the check *ran and
  matched*. The load-bearing one: if the check is silently off (no helper, a
  version mismatch), the three below would pass for the wrong reason. It
  reports `SKIP` rather than `PASS` when there was no drift to hash, so the
  pass keeps meaning something.
- **`mismatch`** — a helper reporting one falsified digest must fail the run,
  the overlay must be **gone**, and the base image must be unchanged. One
  wrong block rather than wholesale corruption, because a single block is
  what a real bad write looks like and is the case a weak check would miss.
- **`stale`** — a helper too old to emit the format header must be reported
  as **version skew, not corruption**. The most consequential distinction in
  the feature: both failures stop the run, so an exit-code check would pass
  either way. What matters is the conclusion an operator draws — told "skew"
  they redeploy a binary; told "your replica does not match" they may reinit
  a perfectly good 50 GiB VM on evidence that was never about the data.
- **`off`** — `-no-checksum` must genuinely skip the check, so the escape
  hatch is real rather than a no-op.
- **`refusal`** — a target with no usable helper must be refused, and the
  refusal must **name `-no-checksum`**. `off` proves the escape hatch works;
  this proves an operator can find out it exists. The defect it was written
  for, 2026-11-04: the refusal named the binary to deploy and then said
  "avoid using features that need the helper" without saying which flag does
  that — the flag's name appeared only in a *different* error — and it was
  read, correctly, as "vmsync cannot be used without the helper". Two greps
  rather than one, because a gate downgraded from a refusal to a warning
  prints the same words and syncs anyway: one matches the error vmsync died
  *on*, the other the words anywhere in the log, and the pair tells a
  downgraded gate apart from an absent one. Costs no sync — the probe runs
  before the target lock and before anything destructive.
- **`bridge-refusal`** — the *other* helper refusal, the one `-compress` and
  `-netbuffer` hit, must name the flag that required the helper and name
  dropping it. A different gate from `refusal`'s, which is the point:
  `-no-checksum` is evaluated **first**, so a bridged run never reaches the
  checksum refusal and is stopped later by the bridge's own preflight — an
  operator who read the checksum refusal as "the helper is a checksum thing"
  would pass `-no-checksum` and be refused anyway. Added 2026-11-05 with the
  wording it checks; writing it immediately found that refusal carrying an
  embedded newline, which put the half naming the remedy on a line with no
  timestamp and no level.
- **`real-corruption`** — the sub-test that makes `mismatch` mean something.
  `mismatch` edits the helper's **answer**, so it proves vmsync refuses a
  commit when *told* the digests disagree — the plumbing. It cannot prove the
  check would notice actual wrong bytes, and the ways it could fail to are not
  exotic: vmsync hashing ranges other than the ones it wrote, the helper
  hashing the overlay's *backing* file instead of the overlay, an off-by-one
  in the range plan. Every one of those passes `mismatch` and commits
  corruption in production. So this one corrupts the bytes for real, via
  vmsync's own `-test=corrupt-before-checksum`, and then asserts the thing
  that actually matters: the corrupted pattern is **not in the base**
  afterwards — read back off the base at the exact offset vmsync logged, which
  is stronger than `mismatch`'s allocation-map digest (that would miss an
  in-place overwrite of already-allocated clusters).

  The fault writes inside a range the run actually wrote, taken from the
  digest plan, because the check only hashes those. A fixed offset would fall
  outside the plan on any small incremental, sail through unhashed, and read
  as a pass for a check that never looked.

Not in the default stage list: two sub-tests deliberately fail a sync, three
temporarily install helper shims under `/tmp` on the target host (removed on
the way out, whichever way the stage ends), and `real-corruption` corrupts
real bytes — healing after itself in the `-reinit` fallback case, where there
is no overlay to discard and the base is genuinely left damaged.

Preflight now also reports the helper's path and version, and warns when it is
missing or version-skewed — because in that state the check is skipped on
every run in the report, and only Stage 13a would otherwise notice.

### Stage 14 (`verify-failure`), opt-in

Stage 2 proves `-verify` **notices** a corrupted replica. This stage proves the
notice **outlives the process that made it**, which is a different property and
the one that actually protects an estate.

The gap it closes: a successful sync rebuilds the target's definition from the
*source's* XML, so every target-only field it does not explicitly write is
lost. A mismatch found at 02:00 was therefore erased by the ordinary
incremental at 03:00, and the promotion at 09:00 saw a replica with a clean
record. Nothing was untrue — the finding was in a log — but nothing that
*decides* anything could see it.

Six assertions, in the order the state moves:

- **`mismatch`** — the finding must be written to the target domain as
  `verify_state=failed` plus a `verify_failed_at` unix timestamp. The
  load-bearing sub-test: with nothing recorded, the two refusals below would
  "pass" by refusing nothing, and the stage would certify an interlock that
  does not exist.
- **`refuse-sync`** — an ordinary sync must be **refused** while the record
  stands, the refusal must not consume the record, and it must **not** count
  toward `-reinit-after-failures`. The exemption matters for a reason easy to
  miss: a non-zero failure count is itself reported by a promotion assessment,
  so counting this would stack a *may be stale* verdict on top of the *may be
  wrong* one that is the real finding.
- **`refuse-reinit`** — a plain `-reinit` must be refused **too**. The
  non-obvious half: a reinit does recopy every byte, so it looks like a repair,
  but it never verifies the result — permitting it would take the domain from
  *known bad* to *assumed good, unverified* while deleting the record that said
  otherwise.
- **`repair`** — `-verify-failure-reinit` must recopy, re-verify, and clear the
  record only on a **passing** verify. This one drives the whole ladder
  unaided: the run it starts is an *incremental*, which copies only what the
  source's dirty bitmap says changed, and the source never wrote to the
  tampered offset — so this run's own verify fails, and the recopy-and-
  re-verify fires for real.

- **`gives-up`** — when the repair's **own** verify fails too, vmsync must stop
  rather than try a third time, and leave the replica recorded faulty for a
  human. The headline behaviour of the feature, and the one sub-test a tamper
  cannot stage: corruption applied from outside is overwritten by the repair's
  full recopy — that is what the recopy is *for* — so the second verify passes
  and you get `repair` instead, whatever you corrupt. This one brings its own
  fault, `-test=corrupt-after-commit`, which writes over the replica **after** each
  copy is committed and confirmed, on every run, incremental or full. So both
  rungs of the ladder fail: copy, corrupt, verify fails, record; full recopy,
  corrupt again, verify fails again, give up. It asserts the give-up branch
  specifically (not the "repair could not be completed" one, which blames the
  mechanism rather than the data), that the log says a third attempt is not
  coming, and that the record is there afterwards.

- **`refuse-promote`** — while the record stands, `vmsync -promote` must be
  **refused**, and `-force-promote` must still get past it *loudly*. The
  assertion the five above exist to make possible: they prove the **sync**
  gate acts on the finding, this is the only one that proves the **promotion**
  gate does — a separate check, in a separate package, on a code path no other
  sub-test crosses, which is why it could pass its own unit tests while
  production promoted the bad replica anyway. A promotion is where a replica stops being a copy and
  becomes what users are talking to, so a replica a comparison has already
  found different from its source is precisely the one that must not get there
  without somebody saying so in a flag. It is checked three ways on purpose.
  The refusal must **name the recorded verification failure in its log**, not
  merely exit non-zero — a promote that never ran at all (wrong binary path,
  unreadable domain) exits non-zero too, and accepting that would record this
  interlock as working on a run where it was never consulted. The domain must
  **not be left promoted**, since a run that calls itself refused and writes
  the role anyway is worse than either outcome alone. And `-force-promote`
  must succeed *and* say what it overrode, because an override that says
  nothing leaves no way to tell a considered decision from a mistake when
  somebody reads this domain's metadata a week later.

  It runs **last**, and that placement is load-bearing: `repair` clears the
  record the moment a verify passes, so a promotion attempted after it would
  meet a clean replica and "pass" by refusing nothing, while `gives-up`
  deliberately leaves a fresh `verify_state=failed` behind — the state a real
  estate finds its replica in the morning after. It reads that record first
  and **skips** if it is absent, rather than reporting a pass it did not earn.
  It puts the role back with `-update-role target` whatever it found, because
  the stage's heal on the way out is a sync and a promoted domain refuses
  those. Needs `TARGET_VMSYNC_BIN` (vmsync on the *target* host): `-promote`
  refuses a remote libvirt URI by design, so it must run where the domain is,
  and without that setting this sub-test skips rather than failing.

Not in the default stage list: four of the six sub-tests deliberately fail a
sync, one deliberately corrupts the replica, and one promotes it (putting the
role straight back). Its baseline is `-force-clean` rather than `-reinit`,
because a re-run after a previous attempt left a record behind would otherwise
be refused by the very interlock under test. Every sub-test's damage is undone
by a `heal_target` on the way out, whichever way the stage ends.

One consequence worth knowing: `heal_target`, which undoes every tamper in this
harness, now uses `-force-clean` rather than `-reinit`, because every tamper
sub-test leaves a `verify_state` record behind and a plain `-reinit` is refused.
That means the heal path no longer exercises the refusal — which is exactly why
Stage 14 asserts it rather than assuming it.

### Stage 16 (`interrupted-reinit`), opt-in

The stage for the one failure a promotion used to accept without a word.

A full copy — `-reinit`, `-force-clean`, or any sync whose computed parent is
empty — renames the good replica disks aside and writes **new base images
directly**, with no overlay to commit at the end, while the target domain keeps
its **old** metadata until the very last write. Kill a run in that window — a
dropped link, an agent restart (the signal handler calls `os.Exit`, so `main()`
never runs), a lost power feed — and the target still says
`last_checkpoint=<old>`, `last_sync_timestamp=<old>`, `replica_source=<set>`,
`failure_count=0`. Every one of those is true about the replica the copy
**replaced** and false about the half-written image now on the disks. So every
evidence check passed, `-promote` booted a half-written machine and reported an
ordinary data-loss window — while the complete copy sat unread in the
`.vmsync-replaced-<unixtime>` files beside it.

`replica_incomplete` on the target's own metadata closes it: written before the
copy destroys anything, cleared by the same `DomainDefineXML` that records
success, and read by the promotion gate as an evidence problem.

This stage is the only place that closure is proven against a **real**
interruption rather than a struct literal, and the distinction is not academic:
the gate is split across two packages — `pkg/failover` decides from a struct,
and the promote command has to fill that struct in from the domain — so a field
missing from the mapping costs nothing at build time and disables the refusal
at run time. That is exactly what happened to the verify record once already.

It needs `-test=die-writing-base` and cannot be done any other way. The window
is inside one process, between a `qemu-img create` and a metadata write, with
no I/O an external harness could interrupt at the right moment. The fault kills
the process (**exit 137**, nothing unwound, no defer, no cleanup, no outcome
record) once a base has been created and taken real bytes. A fault that exited
right after the rename would land in a state `-promote` **already** refuses on
("one or more disk files are missing"), so the stage would be green precisely
when the feature was absent.

What it asserts, in the order the state moves:

- **the interruption happened where it says** — non-zero is not enough, and
  resting on it would make the whole stage vacuous: vmsync refuses an unknown
  `-test` value at flag validation and exits 2 having touched nothing, so
  against a build with the fault removed the run exits non-zero, the target is
  untouched, and several checks below pass trivially. The injection's own log
  line is what proves it fired, and exit **137** specifically proves nothing
  unwound.
- **the record, and the fact that nothing else moved** — `replica_incomplete`
  is present in `virsh dumpxml --inactive` (the persistent definition, which is
  the only copy that outlives the process and the one `-promote` reads), names
  `verb=reinit`, and carries **exactly one** `aside=` stamp; while
  `last_checkpoint` and `last_sync_timestamp` are **unchanged**. That those
  still look healthy is the whole reason this replica used to be promotable — a
  stage where the rebuild had cleared them would be proving the refusal against
  a target any older check would have caught on its own.
- **exactly one `.vmsync-replaced-<stamp>` per disk, all sharing that one
  stamp**. One stamp names one displaced machine; two stamps across a
  multi-disk domain name no coherent set, and the refusal could then tell an
  operator nothing useful about what to put back.
- **an ordinary sync is refused, by name, and changes nothing** — the sync a
  scheduler runs next must exit **1** and say *a full copy of this replica was
  STARTED and never recorded as finished*, with the exact
  `.vmsync-replaced-<stamp>` suffix. Every check a sync makes of such a
  replica refuses it, each for a reason of its own, and the first to meet it
  is the one an operator reads: a half-written base is newer than the last
  sync, which sends them after the clocks. Exit 1 and not 75, because a sync
  that stands down is not counted towards `-reinit-after-failures`. And the
  record, `last_checkpoint`, `last_sync_timestamp`, every disk, every file set
  aside and the source's checkpoints must read the same after it as before:
  a sync that refuses is not a rebuild.
- **`-promote` is refused, by name** — the log must carry the interrupted-copy
  finding *and* the exact `.vmsync-replaced-<stamp>` suffix, and the domain's
  `replication_role` must not have moved. A promote that never ran at all exits
  non-zero too; accepting that would record the interlock as working on a run
  where it was never consulted. What it says of the files under that suffix
  is asked as well: that the rebuild set them aside, and what a disk with no
  such file is. It must not say that the complete replica is there, which a
  rebuild that stopped between two disks makes false.
- **`-force-promote` still gets through, loudly** — it must succeed, say
  `promoted despite` *and* name the finding, and report the data-loss window as
  **unknown**. A figure there would be computed from a checkpoint describing
  the copy that was replaced and printed beside disks holding something else: a
  measurement of a replica that no longer exists, which reads as reassurance.
- **the recovery the refusal names works** — putting the aside files back
  restores the complete replica *exactly* (same inode, so mtime, size and
  allocated blocks all return to their previous values, which a base created
  seconds later cannot match by accident), and it can then be force-promoted.
  A plain `-promote` is **still refused** afterwards, and that is asserted
  rather than glossed over: a rename on the target host tells vmsync nothing,
  and a record a rename could clear would be a record *any* rename could clear.
- **the refusal lifts itself** — re-running the rebuild to completion clears
  `replica_incomplete`, and a plain `-promote` is accepted again with a
  **measured** window. Without this the stage would pass just as happily
  against a build that refused every promotion in the estate, which would teach
  operators to type `-force-promote` without reading what it said.
- **a later rebuild does not replace the record** — on the replica that was
  just rebuilt, two more rebuilds are killed: one that keeps nothing of what
  it replaces (`-replaced-disk-action=delete`), then one that sets aside. The
  second sets aside what the first had written, under a stamp of its own. The
  record must read after it exactly as it did before it, the second rebuild's
  log must say *keeping it rather than replacing it*, and `-promote` must be
  refused in words that say the first rebuild was told to delete, without
  naming the second one's suffix: the files under it are half-written disks,
  and a refusal that names them tells an operator to put them back. A
  rebuild that runs to its end then repairs the replica and clears the
  record.

It forces `-replaced-disk-action=rename` for its own syncs whatever
`REPLACED_DISK_ACTION` says, because with `delete` there are no aside files and
three of those assertions have nothing to look at (the one exception is the
first of the two later rebuilds, which has to delete); the setting is restored on
the way out, and the stage deletes its own aside set when it finishes — **only
when the closing rebuild succeeded**. A `-reinit` renames each replica disk
aside *before* writing its new base, so a rebuild that died after the rename
leaves that set as the only complete copy of the replica, beside part-written
bases that nothing later in the stage rebuilds; swept unconditionally, that line
deleted it. On that path — and on every other way out that can leave a set: a
baseline that failed, a fault that did not fire, a missing `replica_incomplete`
record, or a `Ctrl+C` anywhere between the fault and the recovery — the files
are **reported and kept**, with the `mv` that puts them back, in `report.md` as
well as the log. The three sweeps in the body sit at the only three moments
where a set is provably litter, which is why there is no fourth there; the
phase of the two later rebuilds has one of its own, once the rebuild that
ends it has ended well. Needs
`TARGET_VMSYNC_BIN` (vmsync on the *target* host) because `-promote` refuses a
remote libvirt URI by design, and skips rather than failing without it.

One piece of housekeeping is the stage's own, and worth knowing if you adapt
it. Because the fault unwinds nothing, the **target-side `qemu-nbd` is left
running**, holding the half-written base open — the deferred cleanup and the
signal handler's replay of the stop commands are exactly what `os.Exit` skips.
It blocks none of the assertions (nothing here opens the replica's disks), but
it would hold that file's blocks after any later `rm`, so the stage kills it
by its pidfile in `/run/vmsync` immediately after the run and again from its
cleanup trap. Set `TARGET_RUNTIME_DIR` in `bench.conf` if you ever point
vmsync's `-target-runtime-dir` somewhere else.

Opt-in, and after Stages 7 and 11 the most destructive thing here: it
deliberately leaves the target half-written, promotes it three times and
rebuilds it. It puts the role back each time and an `EXIT` trap does the same on
a die or a Ctrl+C — but a `kill -9` leaves the target `promoted`, and a promoted
target refuses **every** later sync in the estate, not just this harness's.

The same false-positive guards are spread across the stages that would notice
them first: an ordinary promotion of a healthy replica must not be refused over
this (Stage 6), a successful `-reinit` must not leave the record behind
(Stage 3), a restore must arm it before the swap and withdraw it after
(Stage 10), and a run the commit barrier discarded entirely must arm nothing at
all (Stage 15) — that last one is the opposite case, where every base is
provably untouched and the replica is whole.

### Stage 17 (`journal`), default

Cheap — one ordinary sync, no `-reinit` — and in the default list because of
what it guards rather than what it proves.

vmsync writes an **action journal** beside the disks it describes, on the host
that owns them: `<disk dir>/.vmsync-journal/<domain>.jsonl` on the **target**,
append-only, one intent record before a verb acts and one outcome when it
stops, joined by `(aid, seq)`. Nothing ever branches on it — it is evidence,
never an input to a decision — and that is precisely why nothing else here
would notice it quietly ceasing to be written. Its whole value is the record of
an action that **died**: a run killed by `SIGTERM`, a dropped link or a power
cut writes its intent and then nothing at all, and that unmatched intent *is*
the evidence. An estate whose journals had stopped would look identical to one
where nothing ever crashed, and every other stage here would keep reporting
`PASS`.

So this asserts the ordinary case, which is the one that can be asserted from
outside:

- a sync writes an **intent** record (`k=intent`, `verb=sync`) beside the
  replica;
- it carries the `(aid, seq)` join — the **pair**, never `aid` alone, because
  one process can perform two actions under one id and joining on the id would
  pair one run's intent with the other's outcome;
- a **matching outcome** with `res=ok` follows it;
- the intent is written **before** the outcome. Order is the mechanism, not a
  formatting detail: a record flushed at exit would be removed by exactly the
  events worth recording;
- and the finished sync leaves **no `replica_incomplete`** behind.

It reads past the existing file (`tail -n +N`) rather than truncating it: the
journal is shared with every other stage in the run, and a harness that deleted
one to make its own test easier to write would be deleting the one thing the
feature exists to keep. It works out the path the same way vmsync does —
`TARGET_DISK_PATH` when set, otherwise the directory the target domain's own
disks are in — and skips, saying so, when it cannot.

The interrupted half of the journal's story is Stage 16's, where
`-test=die-writing-base` provides the death this stage cannot stage.

### Stage 18 (`colocated`), opt-in

Proves that two target domains sharing one replica directory keep independent
restore point histories. Needs `TARGET_DISK_PATH` set and a reflink-capable
target filesystem; skips cleanly, saying which, without either.

Restore points used to be keyed by the **directory** the replica's disks live in
rather than by the domain, so every domain replicating into one
`-target-disk-path` shared a single store and every policy decision was taken
over the union of both machines' points. Four separate failures followed, and
each is a sub-test here:

| sub-test | what it would catch |
| --- | --- |
| the sync keeps this domain's restore points in its own subdirectory | the layout itself, asserted against the directory vmsync actually creates — which is also what pins this harness's copy of the domain-name encoding against the engine's, so the counts below are known to be reading the right directory |
| a co-located domain's point does not satisfy this domain's interval floor | **starvation.** The floor was measured against the newest point in the shared directory, so with a staggered cron the same replica lost every time; a probe measured one taking zero restore points in 72 hours, while every sync reported success |
| pruning leaves a co-located domain's restore points alone | **cross-eviction.** A retention count meant for one machine was applied to the union, so a busy domain's churn silently deleted a quiet one's history |
| pruning still enforces the count on this domain's own points | that the check above has not passed merely because pruning stopped working altogether |
| the staging sweep leaves a co-located domain's in-flight set alone | **staging theft.** The sweep of abandoned `.incomplete-` directories ran over the shared directory, removing a running sibling's in-flight set — so its rename failed and a sync whose data had already landed was reported as a failure, counting toward `-reinit-after-failures` |
| the staging sweep leaves the shared directory alone | the same, one level up: whose interrupted run left an entry directly in `.vmsync-rp/` cannot be told from its name |
| `-reinit` removes only this domain's restore points | **cross-sweep.** This used to be an `rm -rf` of the whole shared directory, destroying every co-located replica's entire history in one command — while logging that it had removed "the restore points belonging to the replaced replica" |

The co-located domain is **planted**, not replicated: a second live pair would
race the first, so a failure could be a race rather than the defect, and what has
to be proved is only that this domain's sync never reads, prunes or deletes
directories that are not its own. Planting also produces the one thing a second
pair could not conveniently arrange: an in-flight staging directory, which a live
run only has for the seconds it is copying. Everything it plants is removed when
the stage ends.

### Stage 19 (`leftovers`), opt-in

Proves the two halves of `-reclaim-leftovers-after`: that every run **reports**
the displaced sets beside a replica whether or not reclaiming is on, and that
reclaiming takes only what it was asked for. Needs `TARGET_DISK_PATH` set; skips
cleanly saying so without it.

Three of vmsync's own operations leave a full-size copy behind, and nothing used
to remove or even name any of them. The disk asides are made by the **default**
`-replaced-disk-action`, one per disk per rebuild, and they share extents on the
day they are made — so they cost nothing when they appear and approach a whole
replica as the live disk is rewritten around them. The bill arrives as an ENOSPC
on the DR host that fails a commit for every VM on it.

| sub-test | what it would catch |
| --- | --- |
| a rebuild leaves one aside file per disk | the premise. Without it the rest of the stage is asserting things about files that are not there, which would pass silently |
| a run with no duration reports the sets and removes none | **the reporting half**, which is what an estate that has been running a year needs first: the files are already there, and nothing named them. Also pins the default — a sweep that removed anything without being asked would have deleted the documented recovery for a failed rebuild on every estate that upgraded |
| a duration under the floor is refused at startup | `0h` is what somebody writes meaning "off", and `30` is what they write meaning thirty days, which Go will not parse at all. Either obeyed would remove an aside made minutes earlier. Checked by exit code *and* by the files still being there, because "refused" has to mean before acting |
| a fresh aside is not reclaimed | that the age test is doing the work, rather than the sweep taking everything it finds |
| an aside older than the duration is reclaimed | that it does anything at all — the negative tests above all pass trivially against a sweep that is broken. A delta file is planted beside the first aged aside, under the name a rebuild sets one aside with (`<disk>.vmsync-replaced-<stamp>_vmsync-cpt-...`), and has to go with it: counted before the reclaim, so that a file that could not be planted does not pass for one that was reclaimed |
| a co-located domain's aside is left alone | **stage 18's lesson in a new reader.** Replicas normally share one images directory, so a sweep reading the DIRECTORY rather than this domain's own disks charges every machine's asides to every machine, and offers one VM's only good copy as another's reclaimable space |
| a restore point store moved aside is reclaimed | the sub-case nothing could previously name: these directories sit *beside* the per-domain stores, so `-list-restore-points` cannot see them and every point inside them is outside every store. Recorded as SKIP rather than PASS when `-reinit` had no store to move aside |
| nothing is reclaimed while the replica is marked incomplete | **the interlock this feature could not ship without.** While `replica_incomplete` is set, what the rebuild set aside may be the only complete copy of a disk and putting it back is the documented recovery; a sweep that took them would leave a half-written image whose metadata still reads healthy. Asserted by NAME, not by count: the measuring `-reinit` sets a fresh set aside of its own, so a count is satisfied by that set standing in for the aged one a broken sweep just deleted — D files before, D after |
| the sweep said it was standing down | that the check above is reading a refusal and not a sweep that never ran. Until 2026-10-22 the measuring run was a plain sync, which with the marker set is refused ~2,000 lines before the sweep: "nothing was reclaimed" held because nothing could have been, and this is the check that caught it |
| the stand-down does not fail the sync | that standing down is a warning. The run it happens inside is the one repairing the replica, so failing it would turn a protection into an outage |
| the same sets are reclaimed once the replica is complete | the control. An incremental after the repair must take exactly the files the refusal protected — otherwise "nothing was reclaimed" is satisfied by a sweep that never takes those files at all, and says nothing about the marker |

Ages are faked by rewriting the unix stamp in each name, not by moving a clock:
the stamp is what vmsync reads, and changing the host's time would invalidate
every other timestamp the replica carries. The co-located aside is planted rather
than produced by a second pair, for the same reason stage 18 plants its own. The
stage leaves the replica complete and removes everything it planted.

That holds on **every** way out, not only the ordinary one. The per-replica
removal at the end of the body covers completion — it reads the disk list the
stage captured, which survives a closing sync that failed, where re-deriving the
paths from the target's definition might find nothing — and a sweep in the
`RETURN` trap covers the two early returns, the rebuild that failed and the
aside count that came out wrong. Both record their own result before returning,
so nothing downstream still needs the files. Nowhere else in this stage is a
sweep safe: from the rebuild to the reclaim assertions the displaced set *is*
the subject, and while `replica_incomplete` is set it is the documented operator
recovery, so a sweep there would do the exact thing the interlock forbids and
turn a broken reclaim green.

### Stage 20 (`reinit-order`), opt-in — the only stage that starts a target

Proves that a reinit refused because the target is running has destroyed nothing,
on either host. Needs the target domain to exist; skips cleanly, saying which, if
it is absent, if the replica will not boot on the DR host, or if the source has no
checkpoint for the assertions to protect.

The running-target check runs before anything is armed, undefined or discarded.
If it sat after any of those, the most ordinary way for a reinit not to go
through — somebody forgot to shut the replica down — would cost three things,
and each is a sub-test:

| sub-test | what it would catch |
| --- | --- |
| `-reinit` / `-force-clean` over a running target is refused | the guard itself. A guard in the wrong place still refuses, which is why the three below are the ones that matter |
| the refused run left the source's checkpoint chain intact | **a full recopy of the whole machine**, for a typo. The chain was dropped before the check, so the next sync had no baseline to diff against |
| the refused run did not arm `replica_incomplete` | a target the run never touched left carrying a record that refuses every later promotion until some sync clears it |
| the refused `-force-clean` left the target domain defined | the sharpest one. `forceCleanTargetDomain` ran first, and `DomainExists` uses `LookupDomainByName`, which still finds a **running** domain after its definition is gone — so the guard fired one step too late and left the replica as a transient domain with no persistent definition at all |

**Why starting the target is safe here.** The replica is started **paused**.
`libvirtsync.DomainActive` is `state != SHUTOFF`, so a paused domain trips the
guard exactly like a running one, while the guest never executes an instruction —
it cannot write to the replica, and it cannot appear on the network as a second
copy of a production machine. qemu does open the images, so their qcow2 headers
are written even though nothing else is; the stage finishes with a `-reinit` to
leave a freshly written replica. If a sub-test fails in the way 20f describes, the
target is transient by then and destroying it removes the domain outright — the
stage says so at WARNING and the final `-reinit` defines it again from the source.

**It forces `-replaced-disk-action=rename` for its whole body**, whatever the
harness is configured for, and that is a safety net rather than something the
stage reads. Every sub-test above is about a refusal *holding*; under `delete` a
refusal that did not hold would have the reinit remove the replica's disks
outright, destroying both the thing being checked and the fixture every later
stage inherits. Under `rename` the same failure leaves them beside the replica,
recoverable and visible.

The cost is that the stage's two **successful** reinits — the baseline and the
closing one — each displace a full-size copy of every replica disk, and both
sets are swept. The baseline's goes as soon as it is made, so a set does not sit
on the target through the paused boot and the three reinits after it; the
closing one goes from the `RETURN` trap, which is also what covers the stage's
three early returns, all of which come after the baseline has displaced a set.
Left unswept they accumulate run after run, and the first assertion downstream
that counts aside files then fails against **stage 20's** leftovers rather than
against anything vmsync did — which is exactly what happened to stage 28's
aside count.

### Stage 21 (`lock-lease`), opt-in

Proves the target stops holding its run lock for a driver that is no longer there
— CI-10, and a launch blocker. Needs `TARGET_HOST`; skips cleanly saying which if
that, the helper, or a stallable sync is missing.

**`SIGSTOP`, not `SIGKILL`, and that is the whole stage.** Killing a process
closes its sockets, so the target receives a FIN and drops the lock promptly —
the case that always worked. A *stopped* process keeps every socket open and sends
nothing, which is precisely what a partitioned or powered-off host looks like from
the target: no heartbeat, and no FIN either. It needs no firewall rule, touches no
routing, and is reversible with one signal.

| sub-test | what it would catch |
| --- | --- |
| a leased lock is taken when the helper is there | that the leased half is being tested at all, rather than silently falling back and asserting nothing |
| a silent driver still holds the lock before the lease is up | **a lock that goes early**, which can be handed to a promotion while the driver is still writing to the replica — worse than the defect being fixed |
| the target releases a leased lock once the driver goes silent | CI-10 itself: without it, `-promote` and `-restore` on the target stay blocked until sshd expires the session |
| an unleased lock is still held long after the lease | that the leased result above is really the lease's doing. It also makes the WARNING every unleased run prints worth trusting, by showing the consequence it names is real |
| `-break-target-lock` refuses a lock it cannot attribute | the escape refusing correctly. A shell lock records no holder, so nothing can prove its holder is gone, and breaking it anyway is how two writers end up on one replica |
| the resumed driver refuses to commit after losing its lock | the other half of the defect. By the time it resumes the lock may belong to a promotion, so committing into those disks would corrupt what the promoted guest wrote |

The lease is shortened with `-remote-lock-lease 10s` so the stage takes seconds
rather than minutes; what is under test is the mechanism, not the 90-second
default. Both stalled runs are killed mid-copy, so the stage ends with a `-reinit`
to leave a complete replica.

### Stage 22 (`redefine-probe`) — a probe, not a test

> **Answered, 2026-10-04.** The adopt route works on a running domain. libvirt
> accepts a REDEFINE of checkpoint metadata naming an existing bitmap, and a
> normal delete of that checkpoint then has qemu remove the bitmap — no
> `qemu-img`, no raw QMP, no downtime. It works while **paused** too, which is the
> state `-reinit -start` leaves a source in. The metadata libvirt requires is
> `<name>`, `<creationTime>` and the disk with `bitmap=NAME`; the `<domain>`
> definition libvirt's own dumps carry is **not** needed, and nothing validates
> `creationTime`. Shape 1 (name and disk only) is refused with
> `missing creationTime from existing checkpoint`. The stage stays, because it is
> what re-answers this on a different libvirt or qemu.

The only stage here that grades **libvirt** rather than vmsync. vmsync implements
none of what it exercises: the stage asks whether a thing *can* be implemented, so
its answer decides a design rather than grading one. Needs a **running** source,
plus `SOURCE_HOST` and `TAMPER_DISK_DEV`.

**The question.** `-reinit` cannot clear a `vmsync-cpt-*` bitmap that libvirt holds
no checkpoint for while the source is running: qemu has the image open, so
`qemu-img` cannot write it, and libvirt's delete only walks checkpoints it knows
about. The proposed way out is to **adopt** the orphan — redefine checkpoint
metadata naming the existing bitmap, then delete that checkpoint so *qemu* removes
the bitmap through its own path, with no `qemu-img` anywhere.

| check | what the answer decides |
| --- | --- |
| qemu-img cannot write a live image | the premise of the whole design. If this *passes*, the simple fix was available all along and the rest is moot — so it is worth knowing either way |
| **qemu-img reports the bitmap of a checkpoint libvirt lists** | the cleanest measurement here, and it needs no fixture: it runs whenever the source already has a vmsync chain. A checkpoint **is** a bitmap, so when libvirt names one and `qemu-img` reports no bitmap of that name, the two disagree about a bitmap nobody has touched. Both answers have been seen on the same host: on 2026-10-02 a checkpoint made 90 minutes earlier was absent from the image, and on 2026-10-04, after that domain had been restarted, both bitmaps were there and flagged `in-use`. So this is not permanent blindness — it is a bitmap that has not reached the file yet, and a restart is what puts it there. It only runs for checkpoints that declare a bitmap for the probed disk, checked via `checkpoint-dumpxml`, since one covering other disks has nothing here to find |
| **a checkpoint's bitmap is visible in the live image** | which oracle the rest of the stage can trust, and a finding in its own right. vmsync's orphan audit reads bitmaps exactly this way (`disk.BitmapNames`, via `cmd/vmsync/bitmaps.go`), so a failure here says that audit does not see what qemu will refuse the next sync over. It does **not** establish where the bitmap lives — only that the file and qemu disagree, which is enough to make the audit unreliable on a running source |
| a metadata-only delete leaves the bitmap behind | that the fixture is the real defect rather than an approximation of it. This is the documented orphan factory, and if it does not produce one, nothing below tests what it claims. Answered by `qemu-img` where it can see the bitmap and by the live oracle where it cannot — and a *failure* here is informative in its own right: it means the metadata-only delete took the bitmap with it on this host, so the orphan vmsync refuses over cannot be made this way |
| redefine from libvirt's own dumped xml is accepted | the mechanism, in its easiest form. A failure here means the adopt route does not exist on this libvirt at all |
| **redefine from a hand-built xml is accepted** | **the check the stage exists for.** A real orphan has no dumped xml anywhere — that is what makes it an orphan — so vmsync would have to construct the metadata from the bitmap name and the disk it sits on. Four shapes are tried, cheapest first, and the stage reports **which one libvirt took** plus the refusal for each it would not: name+disk, then `+creationTime`, then `+` the dumped domain definition, then `+` a parent in the existing chain. "libvirt refused" and "libvirt refused *this description*" are different answers and only the second is actionable — the first hardware attempt was refused for `missing creationTime from existing checkpoint` and an earlier build of this stage read that as the route being unavailable |
| deleting the adopted checkpoint removes the bitmap | the other half. Adoption succeeding proves nothing if the delete leaves the bitmap where it was |
| the same works while the domain is paused | `-reinit -start` brings a shut-off source up **paused** before the chain drop, so this is the reported failing case rather than a variation on it |

It plants `vmsync-cpt-099001` — a name that satisfies vmsync's own prefix test so
the probe exercises the same classification, but far outside any real chain. If it
cannot clear that again it says so at **WARNING** with the exact `qemu-img` command
and the fact that `-reinit` will refuse until somebody runs it. It refuses to start
at all if a bitmap or checkpoint of that name already exists, rather than destroying
state it did not create.

**Evidence before verdicts.** Every step logs what `virsh` and `qemu-img` actually
said — `checkpoint-list`, `checkpoint-dumpxml`, the raw bitmap names, and the raw
`qemu-img` output when it reports no bitmap array at all — before any check is
derived from it, and a check whose evidence is unreadable is recorded **SKIP**
rather than passed. That is not caution for its own sake: where `qemu-img` reports
no bitmap of a name, "the bitmap is gone" and "the bitmap was never visible here"
produce the identical reading, and an earlier build of this stage reported the
adopt route working on exactly that footing. The stage now carries *which* oracle
proved the orphan exists and confirms its removal through that same oracle.

**Three oracles, and they answer different questions.** Keeping them apart is the
whole design, because asking one and believing another is what produces a vacuous
pass.

| oracle | what it actually knows | when it is wrong to use |
| --- | --- | --- |
| `qemu-img info --force-share` | the bitmap directory **in the file**. `--force-share` buys the lock, not the truth: a bitmap created during this qemu process's life need not be in the file yet | as proof of absence on a running domain. It cannot see what qemu will refuse the next sync over |
| a `checkpoint-create` that qemu **refuses** with `Bitmap already exists` | that **qemu holds** a bitmap of that name, right now, with the domain running. The live oracle, and the one this stage prefers | as proof the bitmap is *persistent* — qemu's lookup does not filter by persistence, so this says nothing about the file |
| a `qemu-img` read with the domain **shut off** | what is in the file **now** | as proof of what was in the file *while the domain ran*. A clean shutdown is itself when qemu writes a persistent bitmap out, so a positive reading can be the shutdown's own doing |

The third one's limit is why the stage's **verdicts** no longer depend on stopping
the domain: the live oracle answers the same question without stopping anything,
and without `qemu-monitor-command` (which would taint the domain). The reset can
still need a stop, but to *remove* a bitmap rather than to read one.

The first one's limit is also what retired an earlier claim in this file. The
2026-10-02 run read "qemu-img cannot see a running domain's bitmaps" as a property
of the host; the 2026-10-04 run, after a restart, read them straight out of the
image. It is a property of the individual bitmap — whether it has reached the file
yet — which is why the stage names which reading it got instead of asserting one.

**The stage makes its own starting point.** It used to stand down on whatever it
found, which made it useless exactly when it mattered: its own previous run
leaves an orphan behind, so every run after the first refused to start and asked
the operator to clean up by hand. Now it clears the ground first:

1. **Every libvirt checkpoint is deleted** — a normal delete first so qemu takes
   the bitmap with it, `--metadata` only as a fallback. This is **destructive**:
   it removes the pair's whole chain, so the next sync for that pair is a FULL
   one. A checkpoint that is not vmsync-named is named in a warning and removed
   anyway.
2. **Leftover `vmsync-cpt-*` bitmaps are swept**, which needs the domain stopped
   — `qemu-img` cannot write an image qemu holds. So this half is behind
   `PROBE_MAY_STOP_SOURCE=yes`, and without it the stage stands down and prints
   the exact `virsh`/`qemu-img` commands to do it by hand.
3. **qemu is asked whether the probe name is free**, by creating a checkpoint of
   that name and deleting it again. This step is why the reset works at all on a
   host where a fresh bitmap is not in the image yet: there the file read in
   step 2 sees nothing and would announce a clean start it has not got — which
   is how two hardware runs went, "clean" followed by `Bitmap already exists`.
   On a host whose deletes do not take the bitmap, this check leaves one behind;
   the assertion below catches that and sweeps once more.

The result is asserted, not assumed — no checkpoints, no vmsync bitmaps, and a
name qemu accepts — because every verdict below reads "there was nothing of this
name beforehand" into itself. P3a is skipped when the fixture is an orphan with
no libvirt record, since there is no dumped xml to redefine from, which is the
whole point of P3b.

**`PROBE_MAY_STOP_SOURCE=yes`** (environment, not a flag) is what lets the stage
stop and restart the source. Two things need it, and only one of them is optional:

- **The reset's bitmap sweep**, which is not optional — `qemu-img` cannot write an
  image qemu holds open, so a leftover `vmsync-cpt-*` bitmap can only be removed
  with the domain down. Without the knob the stage stands down before it starts
  and prints the commands to do it by hand. A domain whose leftovers the chain
  delete already took needs none of this, which is the usual case.
- **The file read of last resort**, reached only when neither `qemu-img` nor qemu
  itself gave a usable answer — bearing in mind the third row of the table above,
  that the shutdown may be what put the bitmap there. Without the knob that one
  check comes out SKIP and the stage says which knob would settle it.

Every path that stops the domain starts it again, including the failing ones, and
the stage stands down rather than continuing against a source that did not come
back — the whole question here is what can be done while qemu holds the image.

### Stage 23 (`reinit-orphan`) — does `-reinit` actually clear one?

Stage 22 asks whether an orphan *can* be cleared on a live domain. This one asks
whether vmsync does it, which is the only version of the question an operator
has. It plants an orphaned bitmap on a **running** source and runs a plain
`-reinit` over it — no special flags, because an operator hitting this passes
none.

**The planted name carries a DEAD generation, deliberately:**
`vmsync-cpt-2510010000-dead-099001`. That is the reverse of what it used to be,
and the reversal is worth reading, because it changed what this stage can
measure.

The plant was `vmsync-cpt-000001` — the name the rebuild's own new chain would
take — so the orphan was a real collision, and **a clean exit was itself the
proof the orphan was cleared**: a surviving one was precisely what made qemu
refuse the rebuild's checkpoint. Asking "does qemu still hold the name?"
afterwards proved nothing then, because after a successful rebuild it held that
very name legitimately, as the new chain's first checkpoint; an earlier draft
reported the one as the other until the stub harness showed every mode failing
the same check.

Generation tokens remove the collision: a rebuild mints its own generation and
never asks for a dead one's name. So the exit code no longer sees the orphan at
all — and the question that used to be useless becomes the right one. **qemu
must no longer hold the orphan's name**, which is now unambiguous because a
healthy replica's names carry a different token. And **the rebuilt chain must
carry a token distinct from the orphan's**, without which a build that reused
the dead chain's generation would pass everything else while leaving the next
incremental building on a name that chain also used.

**vmsync builds the fixture, not the stage.** It seeds with a `-reinit` and then
drops libvirt's record of the checkpoint that rebuild made. That is the orphan
factory the engine documents, and it covers something a hand-written fixture
cannot: vmsync checkpoints **every** qcow2 disk it manages, so a real orphan is
on all of them.

The seed is a `-reinit` rather than a plain sync because a plain **full** sync
refuses to overwrite a target disk that already exists — which is every pair this
stage would run against, since it needs a working replica to start from.
`-reinit` displaces the existing disks first, according to
`-replaced-disk-action` (`rename` by default, or `delete`), and is the only thing
here permitted to. A fixture naming one disk would leave the adopt-then-delete
route claiming a bitmap the other disks do not carry, the delete would fail
looking for it, and the stage would report a failure that existed only in its own
fixture. On a single-disk domain that difference never shows; the pair this was
written against has two. It also fixes the name by construction, since a full
sync's chain starts at `vmsync-cpt-000001`.

| check | what the answer decides |
| --- | --- |
| the planted bitmap is an orphan qemu holds | that the fixture is real. Confirmed with **qemu**, not with the image: a bitmap made during the current qemu's life need not be in the image at all, and on the host this was written against it is not |
| **`-reinit` completed** | that the rebuild ran at all. It no longer proves the orphan was cleared: the names it mints carry a new generation, so a surviving orphan cannot make qemu refuse anything. The two checks below are what prove it |
| **the orphan is gone from qemu** | **the feature**, asked of the component that knows. `qemu_holds_probe` attempts the create and reads the refusal, because qemu-img reads the file and the file lags what qemu holds. Unambiguous only because the rebuilt chain uses a different name |
| **the rebuilt chain carries a new generation** | that the rebuild minted a generation rather than reusing the dead one. Without it, a build that carried the old token forward would clear the orphan, exit 0, and leave the next incremental on a name the dead chain also used |
| **an empty bitmap sweep admits it proves nothing** | that an absence vmsync cannot establish is not reported as one. Graded three ways: *absent* when the audit found bitmaps (telling an operator to reboot a guest over a settled question is how a warning stops being read), *absent* when qemu's own list proved the absence, and **due** when the audit came back empty with only the image having answered. SKIP only when neither reader answered at all |
| **the monitor taint is announced before it is paid** | that the cost of asking qemu is on the record before it is incurred. libvirt marks the domain `custom-monitor` for the life of its run and only a guest restart clears it, so an operator who finds that mark must be able to learn from vmsync's own log why it is there. vmsync says it *before* the call, because libvirt taints before qemu sees the command and a run killed inside the call must still have left the record |
| **qemu's own list is what found the planted orphan** | the end-to-end proof of the whole mechanism. On the census route the planted bitmap must appear in the line naming what qemu holds that the image does not carry — which is what shows the monitor read, and not the qcow2 directory, is what made a live orphan findable. **N/A** rather than SKIP on the image route: nothing is missing there, that host simply flushed the fresh bitmap into the file |
| the sync after it is incremental | that the rebuild left a chain the next run can use. Clearing the orphan and leaving nothing to carry on from has fixed nothing. Decided by the **log**, not the exit code, since that run also verifies |
| **the replica still matches the source** | **the only check here about data.** The run above carries `-verify=fast`, which reads the replica back and compares it against the source. If adopting and deleting had disturbed the tracking that survives it, this incremental would copy too little and the replica would be silently stale — this is what finds that. `fast` stops at the first differing range, so a clean result means the whole image compared |
| **`-reinit` gets past a checkpoint whose bitmap is gone** | the opposite damage: libvirt lists `vmsync-cpt-2510010000-dead-099002` and no disk carries its bitmap. A source host that lost power comes back like this, libvirt refuses to delete such a checkpoint, and no other verb gets the pair out of it. Planted with a `REDEFINE`, so the source keeps running. **N/A** if this libvirt deletes it normally |
| that checkpoint is gone afterwards | that the rebuild dropped the record. Left behind, it gives the next sync a chain with two ends, which it refuses |

**Why not `qemu-img check`.** It was tried here and removed. It needs the domain
**down**, so running it means shutting down the very thing whose *live*
behaviour is under test — and the shutdown flushes the bitmaps and closes the
image cleanly, so what comes back describes the state after a clean close rather
than the state the live operation produced. It also answers the wrong question:
it validates refcounts and cluster allocation, and an image whose bitmap has
quietly lost dirty bits passes it and then under-copies. A check that cannot
fail for the reason you care about is worse than none, because it reads as
reassurance. `-verify` is content-based and runs against a live source, which is
why it carries this weight instead.

What `-verify` still does not establish: that the tracking is right for every
future interval, only for this one. Over-copying would also pass, which is the
safe direction.

One run covers **both** routes the engine has: the sweep after the chain drop,
and the self-healing retry inside `StartBackup` for when the sweep cannot
see the bitmap. Which one did the work is a finding about the host, not a detail:

- **the retry** means the sweep could not see the bitmap, so a bitmap made
  during the running qemu's life is not in the image yet;
- **the sweep** means it was in the image and the audit could see it.

So the stage prints a `ROUTE:` line, quotes the line from vmsync's own log that
decided it, and writes an `INFO` row to `results.csv` — which the verdict
ignores, so it costs nothing and survives into the report. It also prints an
`EVIDENCE` block (`checkpoint-list` plus the image's bitmaps) before seeding,
after the seed, after the metadata drop and after the rebuild under test, the
way stage 22 does. Measured on hardware (2026-10-04): the **retry**.

It **cleans up by adopting and deleting**, not by printing a recipe: a bitmap
left in the chain's own name space would break every later sync for the pair,
including the rest of the bench run. A *checkpoint* of that name is the healthy
end state and is left alone.

**First hardware answer (2026-11-03, `npftest` acting as both hypervisors): it
does NOT clear it.** `-reinit` exited 0, rebuilt the chain with a fresh
generation, left the next sync incremental and `-verify=fast` clean — and left
the orphan exactly where it was, still held by qemu with no libvirt record. Five
of the six checks that existed then pass; the one that fails is the one this
stage was written for.

The orphan is not inert either. Read from QMP on the running domain:
`"recording": true, "persistent": true`, granularity 64 KiB — so it keeps
marking dirty blocks for the life of the domain and is flushed back into the
qcow2, for a bitmap nothing will ever read.

Neither clearing route reported itself, so the `ROUTE:` row reads
`cleared by unexplained` — which is the row assuming an outcome it should be
measuring, and is worth re-wording. Filed as finding 3.11 in the consolidated
audit, with the adopt route stage 22 proves would fix it.

**Why neither route spoke, established afterwards.** All three places that could
have caught the orphan read the same thing — the qcow2 bitmap directory as the
*file* holds it — and a running QEMU has not written the current generation's
bitmaps there. So the pre-drop notice was skipped, the clearing sweep found an
empty set and did nothing, and the per-sync dead-generation report had nothing
to attribute. Not a policy gap; a discovery gap. Measured 2026-11-03 on the same
host: with libvirt's checkpoint alive and *listed*, `qemu-img info --force-share`
reported no bitmap while QMP reported it `recording` and `persistent` — so the
blindness lasts as long as the QEMU process and has nothing to do with being
orphaned. A `virsh save` put the bitmap in the file; so does a reboot.

**Second hardware answer (2026-11-04): it clears it. 8 of 8.** The sweep is no
longer the image read alone — it is the image read unioned with qemu's own bitmap
list, since no supported libvirt API enumerates bitmaps and the file cannot show
one made during the running qemu's life. The `ROUTE:` row now reads *cleared by
the sweep after the chain drop, informed by qemu's own bitmap list*, and the log
behind it says, in order: the taint notice before the call, then `qemu holds 1
checkpoint bitmap(s) … that its qcow2 files do not carry yet:
vmsync-cpt-2510010000-dead-099001`, then `cleared the source's orphaned checkpoint
bitmaps removed=1`. The check this stage was written for passes, and `cleared by
unexplained` is gone — not re-worded, but no longer reachable on this host.

Nothing in the fixture changed to achieve that. The planted name carries a
deliberately foreign generation token, and it is found anyway because
`IsManagedCheckpointName` is a bare `vmsync-cpt-` prefix test: the token matters
for deciding which chain a bitmap belonged to, never for finding it.

The gap that remains is the per-sync report, which still reads the image alone —
see stage 26 below, where it is measured rather than assumed.

### Stage 26 (`generation`), opt-in — a rebuilt chain is a new generation

Stage 23 asks whether a `-reinit` **clears** a dead generation's orphan; on
hardware it does not. This one covers the case where nothing clears it, which
is the ordinary one on a running source: after generation tokens, a leftover
from a dead chain collides with nothing, so nothing fails, and the only way
anybody finds out is that every sync says so.

That is the trade the design made, and it has to be checked in both directions —
the leak must be **reported**, and it must **not** be cleared by a verb nobody
asked.

| check | what the answer decides |
| --- | --- |
| the chain carries a generation token | that names are tokenised at all. Everything below reads the token to tell this chain from a dead one |
| an ordinary sync succeeds with a dead generation's bitmap present | that a leftover is not an obstacle. It cannot collide with the names this chain mints, so a sync that fails here is still treating an orphan as a blocker |
| **the image-only report cannot see a bitmap only qemu holds** | **the known limit, asserted as a pass.** The per-sync report reads the qcow2 bitmap directory on disk, and a bitmap qemu made during its own process life is not in it yet — finding 3.11, by design, since the QMP census is wired to `-reinit` alone. A row that can only fail teaches a reader to skip it; this one moves when the fact moves |
| **stopping the source puts the dead generation's bitmap in the image** | **the hinge of 26e,** and the one read in the stage that nothing holds the image during. If a clean stop did not write the bitmap, the premise does not hold on this host and everything after it is ungraded rather than failed |
| **the dead generation is named in the report once it is in the image** | **the whole trade,** measured where it can be measured. A count would say something is wrong and nothing about which chain it came from or how old it is. Three greps: the header, the full 33-character bitmap name, and `from generation <token>` in the report's own wording — so the pass is about the planted bitmap and its attribution, not about a token appearing somewhere in a log |
| **an ordinary sync does not clear it** | that clearing stays an explicit verb (`-reinit`, stage 23). A sync that removes a bitmap unasked can also remove one it misread |
| **an incremental against another generation is refused** | **the defect the whole design closes.** The target is made to record a checkpoint from a chain that no longer exists. Before tokens both names were spelled `vmsync-cpt-000001`, the chain check compared them equal, and a delta landed on a replica no bitmap described |

The last one is arranged by writing the stale name onto the target's metadata by
hand and restoring it afterwards — a target left recording a checkpoint the
source does not have refuses every later sync. Reaching that state for real needs
a full copy to die mid-flight and the chain rebuilt afterwards; what cannot be
faked is whether the **engine** refuses on it, which is what this runs.

**What has no end-to-end stage, and why.** A collision that survives the token —
a bitmap left at the next number *inside* one generation — cannot be arranged
from this harness's primitives. Every failing incremental triggers
`cleanupOrphanedCheckpoint`, which deletes the checkpoint whose copy did not
finish; and `die-writing-base`, the one fault that exits without unwinding,
refuses an incremental by design. The engine prevents that state two independent
ways. Making it reachable would mean adding a fault hook to production code for
a test's benefit. It keeps unit coverage (`TestCollidingBitmap`) and hardware
coverage of adopt-and-clear (stage 22).

**First hardware answer (2026-11-03): the trade is not honoured.** Four of the
five checks pass — names are tokenised, an ordinary sync succeeds with a dead
generation's bitmap present, it is not cleared by a verb nobody asked, and an
incremental against another generation is refused. The one that fails is the one
carrying the trade: **the dead generation is not named in the report.** Nothing
in the run mentioned generation `2509010000-f00d` while its bitmap sat there
recording.

**Second hardware answer (2026-11-04): still 4 of 5, and now by design rather
than by accident.** The same check fails, and the reason is a decision: the qemu
bitmap census is wired to the reinit path only, so a pair that never reinits is
never marked `custom-monitor`. This report runs on every sync of every pair and
therefore still reads the image alone — which on a running source cannot show a
bitmap made during the current qemu's life. Measured, not assumed.

What changed around it is that the leak is no longer invisible everywhere:
stage 23 now clears the orphan, so an existing one is findable by running
`-reinit`. It is still not findable by watching ordinary syncs, which is what
this check is about. Finding 3.11.

**Third hardware answer (2026-11-07): the same 4 of 5, unchanged.** Same cause,
and the run's own log confirms it from the other side — no `could not read the
source's disks for dirty bitmaps` warning, so the image read worked and simply
found nothing in the file.

**What the stage does about it now (2026-11-08).** A row that can only ever fail
is a row people learn to skip, so the one check became three, and the stage
measures both sides of the limit instead of asserting the half that cannot hold:

- **Before anything is flushed,** the report's blindness is asserted as a
  *pass*. It carries the same fact finding 3.11 does, and it fails if a build
  ever starts naming a bitmap that exists only in qemu's memory — which would
  mean the engine had gained a reader it does not have.
- **Then 26e stops the source and starts it again,** which is what moves a
  persistent bitmap out of qemu and into the qcow2, and asserts that an ordinary
  sync then names the generation. Behind `PROBE_MAY_STOP_SOURCE=yes`, the knob
  that already authorises stopping the source for stages 22 and 23; without it
  both of 26e's rows stand down naming the knob, rather than failing.

Keeping both halves is the point. Asserting only the second would let a reader
diff a 4-of-5 run against a 5-of-5 one and read the newly passing row as the
*gap* having closed, when all that changed is that the harness flushed the
image first.

Measured on `npftest` 2026-11-08 (libvirt 12.0.0 / qemu 10.2.2, throwaway
domain) before building it, because two of the stage's existing checks depend on
the answer: the bitmap is invisible to `qemu-img` for the whole life of the qemu
that made it, present with `flags=['auto']` once the domain has stopped, and
present with `flags=['in-use','auto']` once it has been **started again** —
qemu reloads a persistent bitmap when it reopens the image, and does so whether
or not libvirt's checkpoint metadata survived the stop. So `start` is *not* the
`virsh restore` this project measured leaving a bitmap unloaded, and 26c's
`an ordinary sync does not clear it` survives the power cycle: the live oracle
still finds qemu holding the name afterwards.

**It cannot be measured on `npftest` itself.** An ACPI power button needs
something inside the guest to honour it, and that fixture has a 196 KiB disk and
no channel of any kind — seven requests over 90s left it `running`. 26e stands
down there rather than destroying the source to force a flush, because a destroy
would also risk leaving the live chain's own bitmap unflushed or `in-use`, which
libvirt refuses the next incremental over outright. This one needs a fixture with
a real OS and a guest agent.

This stage also seeds with `-reinit` rather than a plain full sync, for the same
reason stage 23 does: a full sync refuses to overwrite a target disk that already
exists, and in stage order this one runs after stages that leave a complete
replica. With a plain seed it stood down and its result went unmeasured — which
is worse than a measured failure, and was how the 2026-11-04 run first reported
it. The orphan is planted *after* the seed, so a reinit there has nothing of this
stage's fixture to clear.

### Stage 27 (`qmp-census`), opt-in — can vmsync ask qemu, and what does it cost?

A **probe**, like stage 22, and read like one: every row is the platform's
answer on this host and build. A FAIL means this libvirt and this qemu behave
differently from the host the bitmap census was measured on — not that vmsync is
broken.

The census exists because **no supported libvirt API enumerates dirty bitmaps**,
and the qcow2 directory cannot show one made during the running qemu's life. So
vmsync asks qemu directly, through `query-named-block-nodes`. Everything about
*parsing* that reply is unit-tested against a captured one with an injected
query; what no unit test can reach is whether this host still behaves as the
design assumes — which is also precisely what an unsupported interface can
change under you at a libvirt upgrade.

| check | what the answer decides |
| --- | --- |
| **the monitor answers the bitmap query** | whether the route exists here at all. A host that refuses the passthrough falls back to the image read alone, which is a supported state vmsync warns about rather than failing on — so this FAIL is a capability finding, and the three checks that read the reply record SKIP |
| **the reply keys each disk by its file path** | the mapping's only key. Never the node name: measured on a two-disk domain, `libvirt-1-format` was **vdb** and `libvirt-2-format` was **vda**, so anything reading the number cross-maps one disk's bitmaps onto another with nothing in the result to show it |
| **the bitmaps sit on the qcow2 node** | that the mapping stays single-valued. The protocol child reports the *same* file path, so bitmaps on both would be counted twice for one disk and the adoption XML would name its target device twice |
| **qemu reports a bitmap the image does not carry** | **the premise of the whole route**, asserted directly rather than inferred from stage 23 clearing something. If a host reports it in both, nothing is broken — that host flushes a fresh bitmap into the file — but the census is redundant there rather than load-bearing, and the row says so |
| **a read-only connection is refused the monitor** | what vmsync's degradation path is written on. The refusal is in the public wrapper, before any driver dispatch, which is why no ACL setting re-enables it and why it taints nothing |
| **libvirt records the monitor taint once per run** | what asking actually costs. Per domain **run** means one log line per guest boot; per *call* would mean one per reinit, and vmsync's own notice — said once per domain per process — would then understate it |

**It plants nothing.** The live chain's own bitmap is already one qemu holds and
the image lacks, so there is no fixture to build and nothing to unwind. Stages 22
and 23 both manufacture an orphan and both have to clean up after it; a stage
that cannot leave a mess cannot leave one behind on a failure either. The one
write is a seeding `-reinit`, for the same reason stages 23 and 26 seed that way.

**First hardware answer (2026-11-04, `npftest` acting as both hypervisors): 6 of
6.** The monitor answers, the file path is the key, the bitmaps are on the qcow2
node, qemu reports the live chain's bitmap while `qemu-img` does not, a read-only
connection is refused, and the taint is recorded once and does not grow on a
second query. Every assumption the census rests on holds on this host.

### When a planting stage stands down (23 and 26)

Both stages build their fixture with the same `plant_orphan`, so a `stood-down`
row from either carries one of six verdicts. They are **different findings about
different components**, which is why they are no longer recorded as one:

| verdict in `results.csv` | what it means | what to do |
| --- | --- | --- |
| `name was already a checkpoint` | the source already had a checkpoint of the probe's name before the stage planted one | stage 23 clears the chain first (`probe_reset`) and so rarely sees this; for stage 26, look at what put it there |
| `name was already an orphan` | qemu holds the bitmap and libvirt has no record of it — an **earlier run's** plant, not this one's | clear it as that run's cleanup message describes, then re-run |
| `plant refused by libvirt` | the `checkpoint-create` itself was refused; libvirt's own words are quoted in the log | run the quoted `virsh` command by hand |
| `metadata delete did not take` | the probe is still a live checkpoint, so there is no orphan | a libvirt that will not drop metadata for a leaf checkpoint; stage 22 covers the same ground |
| `host produces no orphan` | after the metadata drop qemu no longer holds the bitmap either, so this host cannot produce the leftover | a finding **about the host**, not a failure. Stage 22 reports it in more detail |
| `existence probe inconclusive` | the live oracle could not answer whether qemu holds the bitmap | read the probe's own line in the log. Deliberately **not** recorded as `host produces no orphan`: a question that was not answered is not an answer |

The planter makes exactly **one** `checkpoint-create` and a **metadata-only**
delete. Both stages used to ask the existence oracle *before* creating — and
that oracle answers "the name is free" by creating a checkpoint and deleting it
again, so on a host whose normal delete leaves the bitmap behind, the question
manufactured the very thing it was asking about and the real create was then
refused for "Bitmap already exists". Reading the create's own refusal
distinguishes the two cases without touching the source twice.

All six outcomes, and that call sequence, are driven without hardware by
`./selftest.sh`.

### Stage 28 (`ignore-disk`), opt-in — a disk vmsync cannot replicate

The only stage that changes the **source** domain's device list. It attaches a
raw disk — the one thing vmsync now refuses to replicate — and detaches it again
from a `RETURN`/`EXIT` trap.

Before this refusal existed, such a disk was skipped with one `INFO` line and
the run carried on: the replica had a definition, a checkpoint chain and a green
exit code while missing a volume, and nothing reported it. Two flags say it was
meant, and they differ only in what the replica's own definition ends up saying:
`-ignore-disk` leaves the `<disk>` exactly as the source declares it,
`-drop-disk` removes the element.

| check | what the answer decides |
| --- | --- |
| the planted raw disk is visible in the source's definition | the fixture. An attach that reported success and produced nothing would make every refusal below pass for the wrong reason — no disk, no refusal |
| **a sync is refused while the source has an unnamed raw disk** | **the whole point.** The old behaviour was to skip it and succeed |
| the refusal names the disk and its format | that the message is a fact about the domain rather than a vmsync defect an operator goes looking for |
| the refusal offers both flags | that it says what to do and not only what is wrong |
| **a device the domain does not have is refused** | error injection: `-ignore-disk=vzd` for `vdz`. A silently-accepted typo leaves the real disk unaccounted, so the run refuses for the very disk the operator had just excluded |
| the same disk in both flags is refused | they ask opposite things about the definition; picking one silently would make the other flag do nothing |
| `-ignore-disk` lets the sync through, and the disk **stays** in the replica's definition | the flag's own meaning. This is what makes the replica usable where the target provides that storage by other means |
| `-drop-disk` lets it through, and the disk is **gone** | the other flag's meaning. Left in, the replica would point at a file on the source host that nothing replicated |
| each records its own metadata field, and moving a disk between the flags moves the record | during a failover the replica's metadata is all there is. Without it a replica missing a disk reports a recent checkpoint and `failure_count` 0 |
| **the same flag a second time keeps the disk out and the record intact**, for both flags | the replica's definition is rebuilt from the **source's** XML on every successful sync, so an exclusion is re-applied each run rather than inherited. A removal that became first-run-only would leave run 2 of a long-standing pair describing a complete replica of a partial one |
| and the second `-drop-disk` run is as quiet as the first | the configuration-loss baseline is rebuilt minus the dropped set each run too. One taken from the untouched source on a later run brings the alarm back on every ordinary sync |
| **withdrawing the flag is refused, and the refused run changes nothing** | the question an operator actually asks — an edited cron line, a wrapper that lost an argument. Nothing in vmsync *reads* these two fields back, so what refuses is the unnamed-unreplicable-disk gate, and the record of the last **successful** run has to survive the refusal |
| **dropping a disk does not trip the configuration-loss alarm** | removing one `<disk>` drops the counts of `disk`, `driver`, `source`, `target` and usually `address` and `alias`. Compared against the untouched source that logs "something in the patching path has dropped configuration" on **every** successful run of such a pair — and that alarm is the only guard on the replica's definition |
| detaching the planted disk restores the fixture, and an ordinary sync works again | the teardown, asserted rather than hoped for |

**Attached `--persistent`**, which is live *and* config, deliberately: the
engine refuses on the **live** domain XML while the agent's inventory reads the
persistent one, so a `--config`-only attach would make the refusal invisible to
this stage and a `--live`-only one invisible to the next run.

**It therefore needs a fixture that can hot-plug and hot-*un*plug a disk**, and
that is a property of the guest, not of vmsync. The attach needs a machine type
with a free slot — `q35` with a spare `pcie-root-port`; a plain `pc` fails with
*"Bus 'pci.0' does not support hotplugging"*. The detach needs a running OS with
virtio drivers to acknowledge the PCI unplug: without one, the config entry is
removed and the **live** one is not, which is the document vmsync refuses on —
and only a stop clears a live-only entry, because that document belongs to the
running qemu.

**A `q35` whose root ports are all taken fails too**, with *"No more available
PCI slots"* — a different refusal from the machine-type one, and the one a
fixture that has grown actually meets. A virtio disk is a PCIe device, so
libvirt will only place it in a free `pcie-root-port`, never on a legacy PCI
bus; an empty `pcie-to-pci-bridge` is no help, and root ports cannot be
hot-added. The stage answers this from the **topology** and not from that
message, because `libvirtd` formats its own errors in the daemon's locale — and
a daemon with an idle timeout is restarted by whichever client next wakes it, so
the language is not stable even on one host. The stand-down names the fix in the
**row** as well as the log, since `report.md` is what survives the run: add
another `<controller type='pci' model='pcie-root-port'/>` to the definition and
cold-restart the domain, a guest reboot keeping the same qemu and not picking it
up.

**So it will not plant a disk the fixture cannot give back.** The source has to
be running, since vmsync refuses an inactive one before it looks at any disk,
and one of two things has to hold:

- the source has an `org.qemu.guest_agent` channel, so there is a guest in
  there that can answer the unplug; or
- `PROBE_MAY_STOP_SOURCE=yes`, which lets the teardown stop the domain to clear
  a live-only leftover — gracefully if ACPI is answered, by `destroy` if it is
  not, and started again either way.

Without one of them the stage stands down, naming which to arrange, and plants
nothing. The alternative is a disk left in the live definition, refusing every
sync for the rest of the run **and the next one**.

Measured on a bare throwaway fixture (q35, no guest OS, one spare
`pcie-root-port`, `PROBE_MAY_STOP_SOURCE=yes`): **39 checks pass and nothing
skips**. Two consecutive runs both pass, which is the thing worth measuring
here: each leaves the source carrying only its own disk, the replica's disk
directory holding only its own image and no displaced set, and the replica's
definition naming neither planted disk — so the second run's exact-aside count
is counting only what the second run made.

**It stands down** rather than running if the source already carries a non-qcow2
disk, or already has a disk at `vdz`. Planting a second would leave two to clean
up and make every assertion ambiguous about which disk was refused. The aside
phase below stands down on its own, without taking the stage with it, if `vdy`
is taken or `TARGET_DISK_PATH` is unset.

#### The aside: the replica file of a disk that stops being copied

A pair that replicated a disk and then excludes it leaves a **full-size file on
the DR host that no later run asks about**: every per-disk step iterates the
disks being copied, and the leftover reporting recognises a displaced set only
by the `<base>.vmsync-replaced-<unix>` shape, which a file still under the
ordinary disk name does not have. vmsync renames it aside instead, and this
phase is what holds it to that.

**On a disk the bench plants, never one the fixture already had.** Excluding
somebody's own disk renames its replica aside and writes the next checkpoints
without a bitmap for it — `StartBackup` takes the *filtered* disk list — so
the only way back is a full re-copy. That is not a thing a test may do to a disk
it was merely given. The phase attaches its own 8 MiB qcow2 at `vdy`, proves the
claim on that, and deletes it.

**It runs before the raw plant**, and both reasons are properties of the
fixture. There is one spare `pcie-root-port` on the rigs this runs on, so the
two plants cannot coexist; and an excluded disk still attached when a **flagless**
sync runs rejoins the replicated set with no replica under the ordinary name,
which vmsync refuses with *"this replica's disk for … is missing from the
target"*. The stage ends with exactly that flagless sync, so the phase has to be
finished and detached before it.

**Taking the disk into the pair costs a `-reinit`**, which is the engine's own
remedy rather than a shortcut. An incremental run stats every replicated disk on
the target and refuses the whole run for one whose replica file is missing — and
a disk attached after the pair was built always is. Full-versus-incremental is
one run-wide decision, so there is no per-disk fallback to fall back to. The
reinit then renames every *existing* replica aside on its way through, which is
why the phase sweeps before it asserts a count.

| check | what the answer decides |
| --- | --- |
| the planted qcow2 disk is one vmsync will replicate | the fixture. `--subdriver qcow2` is what puts `<driver type='qcow2'/>` in the definition, and that attribute is the only thing that makes the disk replicable — read from the same document the engine reads |
| a reinit takes the newly attached disk into the pair | the premise, and the one step a plain sync cannot do |
| **the adopted disk has a replica file of its own** | without it there is nothing for the exclusion to displace and every check below passes on an absence |
| **a sync stays incremental after the source's disk file is renamed** | the planted disk is snapshotted and flattened with `virsh blockpull`, which leaves it on the overlay's file alone. libvirt carries the checkpoint's bitmap across, so only the name has changed. A vmsync that names the replica after the source's file refuses every sync from then on, until a full copy |
| and the replica keeps the file its definition names | the replica's own file is still there and no second one appeared. A second file means a full copy was made under the new name; a renamed one leaves the definition naming a file that is gone until the run ends, and a promotion in between cannot start |
| a sync excluding a previously replicated disk succeeds | that the exclusion is honoured for a disk that *was* being copied, not only for one that never was |
| **its replica file no longer sits under the ordinary disk name** | the unreported full-size orphan this phase exists for |
| it was renamed aside rather than deleted | it is the last replica of a disk somebody has just said they manage another way, so it has to go where an operator can still find it |
| and the run that made it reports it as a displaced set | on *that* run, not the next: an aside nothing names is the same orphan under a different spelling |
| **a later run still attributes the set to this replica** | the sweep attributes a set by a base name the replica owns, and after the rename that base is in neither the definition nor the disk list. A set reported once and then lost is one `-reclaim-leftovers-after` can never reap. Asked while the disk is still attached, because the engine refuses a run whose `-ignore-disk` names a dev the source does not declare |
| and makes no second aside of the same disk | the ordinary name is gone, so there is nothing left to displace and a run that displaced an already-displaced disk would make one aside per run |

**The rename is undone before the exclusion is tested.** The two rename checks
run on the planted disk, never on one of the fixture's: a pull copies a disk's
whole content into a new file and leaves the VM on it. Afterwards the phase
copies the planted disk back onto its original file name with `virsh blockcopy`,
because the exclusion checks look for the replica by the name of the source's
file. If the name cannot be put back, those checks are recorded as skipped.

**The phase deletes its own aside, and nothing else can.** Once the disk is
detached the set is unattributable for good: the engine matches a displaced set
against the replica's own disk paths, and after the exclusion that entry names
the **source's** path, so `sweep_replaced_disks` builds its glob in the wrong
directory and no `-reinit`, `-force-clean` or `-reclaim-leftovers-after` will
report or reap it either. The teardown sits outside every assertion block, so a
phase that stood down after planting still gives the disk and the root port
back.

**If a run dies badly enough to leave the planted disk attached**, every later
stage's syncs are refused and nothing names the cause — the disk is raw, so
`source_qcow_devs` cannot see it and stage 15's count, the base fingerprints and
the target paths all still look right. The warning the stage prints on its way
out gives the exact `virsh detach-disk` that removes it.

### Stage 33 (`stop-signal`), opt-in — a stop signal ends a run through its cleanup

The claim: **a sync that is told to stop gives the source back before it ends,
however often it is told. A run stopped at the very end of its copy leaves a
pair the next sync can use, and one stopped while libvirt is starting its
backup job leaves no job behind. A run that is ended with no cleanup at all
while it commits has written on the replica what it was about to do, and has
left its delta files beside the disks. The next sync finishes that commit from
them before it copies anything; without them it refuses, and a rebuild repairs
the replica. A rebuild finishes nothing: the delta files beside a disk go the
way that disk goes, removed with it or set aside under its name. And a rebuild
that is told to stop is not cut off between the record it writes on the
replica and the disks it sets aside: told before it comes to the record, it
writes none; told after, it sets the disks aside first, and the cleanup of
the stop waits for that.**

The first stop signal starts the cleanup: the guest is thawed, a source
suspended for `-verify` resumed, the backup job stopped, the exports torn
down. A second, a third and a fourth are logged and change nothing, and each
of those lines says that the fifth ends the run at once. Two signals are what
a supervisor sends: systemd signals every process of `vmsync-agent`'s unit,
and the agent signals each vmsync it started on top of that.

| phase | what the run is sent | what must hold |
|---|---|---|
| 33a | two SIGTERMs while `-test=stall-after-backup-start` holds it still with its backup job open | the run logs the second signal, ends through its cleanup, and says which signal would have ended it. No backup job and no checkpoint of that run stay on the source, and the next sync is incremental and verifies |
| 33b | two SIGTERMs while `-test=slow-backup-start` holds its guest frozen | the guest's own agent says it is thawed after the run, and the rest as in 33a |
| 33c | five SIGTERMs in the hold of 33a | the run logs the fourth and says that the fifth ends it. The sync after it removes what that left on the source, is incremental and verifies |
| 33d | one SIGTERM when its last disk is complete | the cleanup removes that run's checkpoint from the source while the run is on its last steps, so the run fails and the replica keeps the checkpoint it had. The next sync is incremental and verifies |
| 33e | two SIGTERMs when the run says it is starting its backup, a moment before it asks libvirt for the job | the run ends through its cleanup, and no backup job and no checkpoint of that run stay on the source. The next sync is incremental and verifies |
| 33f | SIGKILL when the run says that it commits | the replica records which disks that commit was started into (`replica_committing`). The next sync is an ordinary one: it says that it has finished the commit a previous run left, is incremental, and leaves neither the record nor a delta file beside the replica's disks. A sync with `-verify=full` after it finds the replica equal to its source |
| 33g | nothing: a sync is started while a disk that record names is held open for writing on the target | it stands down with exit 75, says so, and leaves the record, the recorded times and the files on the target as they were |
| 33h | SIGKILL when a second run says that it commits, and its delta files are then removed from the target by hand | the next sync fails, with an exit that is not 75, says that the delta file is gone and that a rebuild repairs the replica, and leaves the record, the recorded times and the files as they were. A rebuild (`-reinit`) that is made to delete what it replaces then ends well, says that it removed the delta files, and leaves no record and no delta file, not even one the stage plants beside a disk. A sync with `-verify=full` after it is incremental and finds the replica equal to its source |
| 33i | nothing: a rebuild that is made to set aside what it replaces, with a file named like a delta file planted beside the first disk of the replica | it ends well and says that it set the delta files aside. No delta file is left beside the replica's disks, and what is set aside for that disk on the target is exactly the disk as `<disk>.vmsync-replaced-<stamp>` and the planted file as `<disk>.vmsync-replaced-<stamp>_vmsync-cpt-bench-planted`, one stamp for both. The sync after it is incremental and verifies |
| 33j | one SIGTERM while `-test=stall-after-chain-drop` holds a rebuild still, done with the source and with nothing of the replica touched | the hold lets the rebuild go when the signal arrives, and the rebuild writes no record of an unfinished copy on the replica (`replica_incomplete`). That record, the checkpoint and the time the replica records, and every disk with what is set aside for it read the same after the rebuild as before it. vmsync's checkpoints on the source are gone by then: the rebuild had finished with the source before it was held |
| 33k | one SIGTERM while `-test=stall-after-record` holds a rebuild still for three seconds, its record written and no disk moved | the run does not end before it has set every disk of the replica aside, under the stamp that record names (`aside=`). A rebuild after it ends well and takes the record away, and the sync after that is incremental and verifies |

**How the signals are sent.** A watcher waits for a line of the run's log and
signals the run, which it finds as the vmsync whose command line names that
run's own metrics file. It looks for the line a hundred times a second, and the
signals are three hundredths of a second apart.
The log of a phase that is tried more than once is removed before each try, so
that a line left by the try before cannot stand for the run being watched.

**33c, 33d, 33e, 33f and 33h depend on when a signal lands**, and are tried up
to three times. 33c is graded when the fifth signal reached the run before it
had ended, 33d when the cleanup did remove the checkpoint, 33e when the run was
told to stop before the start of its backup job had answered, and 33f and 33h
when the kill left a disk of the replica newer than the time on record for it.
Otherwise the check is recorded as `N/A`. The syncs after 33c, 33d and 33e are
graded either way; those of 33f, 33g and 33h are made only when 33f was graded,
and those of 33h only when its own kill landed as well. 33i kills nothing and
is made whether or not those kills landed, and so are 33j and 33k after it.

**33d is the window this stage exists for.** Once its last disk is complete, a
run still stops its exports and stamps the replica before it keeps its
checkpoint. A stop signal that lands there has the cleanup remove the
checkpoint, and a run that went on to record it would leave a replica naming a
checkpoint its source no longer has: every later sync is then refused.
vmsync's own tests pin the rule that prevents it
(`cmd/vmsync/checkpointfate_test.go`); this stage shows what the pair is left
with.

**33e is the moment a cleanup can come too early.** libvirt shows no backup
job until it has made one, and the cleanup looks for the job once. So a run
that was told to stop does not start a job any more, and a cleanup that finds
the start still out waits for libvirt's answer, fifteen seconds at the most,
before it stops the job and removes the checkpoint. The stage reads from the
run's log whether the signals came that early: the run says that it received
the signal before it says which port its backup job exports the disks on, or it
never says the latter. A run stopped later than that is what 33a covers; what
it left is checked all the same. It needs no agent in the guest.

**33f is the kill that no cleanup answers.** `qemu-img commit` is a process on
the target, and it goes on when the vmsync that started it is gone. The disk it
writes ends up newer than the time the replica records for it, and a sync
takes such a file for one somebody else wrote: with nothing else on record it
refuses the replica, and so does every sync after it. So a run records which
disks it is about to commit into, before its first commit, and keeps its delta
files until it has recorded that every commit ended. The next sync finishes the
commit from those files: it commits them again, which completes each disk
however far the first attempt got, and only then copies. The stage looks at the
replica only once no `qemu-img` on the target names one of its disks any more.
It asks the guest to write first where `GUEST_DIRTY=yes` and the agent runs
commands, since a run with nothing to commit never says that it commits and is
not killed. A vmsync without the record fails 33f's first check, and the stage
rebuilds the replica at the end so that whatever runs after it has a pair that
syncs.

**33h is what is left when those files are gone.** The stage kills a second
run in its commit and removes its delta files from the target, as somebody who
tidies a datastore would. Nothing on the target can complete those disks any
more. The sync that follows must refuse and must not copy: a delta file of its
own beside a record that is still there is one the sync after it would commit
as if it finished that commit, and a replica that is not whole would then be on
record as one that is. A rebuild is the repair. Before it, the stage leaves an
empty file beside a disk under the name of a delta file, because a rebuild
starts a new chain of checkpoints and no later sync would name such a file
again: the rebuild has to remove it, or a promotion refuses over it for good.
That rebuild is made with `-replaced-disk-action=delete`, whatever
`REPLACED_DISK_ACTION` says, so that the phase means the same on every bench.

**33i is the other action.** A rebuild that keeps the disks it replaces has to
keep the delta files beside them: where a commit into a disk did not end, its
delta file is what completes that disk, and a copy set aside without it could
never be made whole. The stage plants a file under the name of a delta file
beside the first disk of the replica, after it has cleared away what its own
kills left beside the disks and what an earlier rebuild set aside, and rebuilds
with `-replaced-disk-action=rename`. The file has to end up under the name the
disk was set aside with, followed by what followed the disk's name in its own.
That name does not start with the disk's own name and an underscore, so no
promotion takes it for a delta file of the new disk, and it starts with the
name the leftover sweep knows a displaced disk by, so
`-reclaim-leftovers-after` removes it with the disk (stage 19 checks that).
What the rebuild set aside is removed again before the stage goes on.

**33j and 33k are the two sides of one moment.** A rebuild records on the
replica that a full copy of it has started, and sets the disks aside about a
quarter of a second later. A run that ends between the two leaves the disks of
the last sync in place, whole, under a record that calls them half-written and
names files that are not there, and a promotion is refused over a replica that
is intact. The cleanup of a stop signal would be one way to get there: it
cancels the commands the run still has to send to the target, the renames
among them. So a rebuild finishes with the source first, asks right before
its record whether it has been told to stop, and is waited for by that cleanup
once it has asked.

Neither side can be met by a signal sent from outside, so each phase holds
the rebuild at its place with a fault. 33j: between the source and the record
a real run spends milliseconds. `-test=stall-after-chain-drop` holds the
rebuild there and lets it go when the signal arrives. It then comes to its
record while the cleanup runs, which is what a rebuild at work on the source
does, and must write none: the target has to read as it did before. A vmsync
that marks the replica all the same fails here, and so does one whose signal
handler does not tell the rebuild to stop before it starts its cleanups. The
phase also shows the order on a real pair, since vmsync's checkpoints on the
source are gone when the rebuild is held. Only vmsync's own are read: a
rebuild leaves another tool's where they are. 33k: the cleanup takes a fifth
of a second before it cancels, about as long as the rebuild needs from its
record to its renames, so whether a cleanup that does not wait cuts the
rebuild off depends on the host. `-test=stall-after-record` holds the rebuild
for three seconds right after the record. Every disk must then be set aside
under the stamp the record names, which only a cleanup that waits allows.

Both rebuilds are made with `-replaced-disk-action=rename`, whatever
`REPLACED_DISK_ACTION` says, because a rebuild that deletes leaves nothing to
look for; the rebuild that repairs the replica after them does what the bench
is set to. A vmsync that does not know a fault fails the first check of the
phase that needs it. What 33j and 33k cannot stage is a run that is killed, or
a target that fails the rename, between the record and the last rename: the
record then stays on disks that were never moved.

**33g needs a writer, and a real commit ends too soon to be one.** The stage
starts a `qemu-nbd` on the target that exports the disk read-write and serves
nobody: it holds the image with the same lock a commit holds it with, and
writes nothing. It is found again by its pid file *and* by its socket in its
command line, and ended whatever the sync did. Where no `qemu-nbd` can be
started, 33g is recorded as `SKIP`.

**A guest without an agent cannot be frozen.** 33b is recorded as `N/A` there
and makes no sync after it; everything else still runs.

It needs `TAMPER_DISK_DEV` (the disk whose export tells whose backup job is
running), a running source and a shut-off target, and it stands down when a
backup job is already running on the source. About a minute and a half on a
small guest, and longer by two full comparisons of the replica (33f, 33h) and
three rebuilds of it (33h, 33i, and the one after 33k).

```bash
./bench.sh --stages stop-signal
```

### Stage 32 (`frozen-start`), opt-in — a guest is frozen for the start of its backup, and no longer

The claim: **vmsync keeps a guest frozen for one thing, the start of the backup
job, and gives it back the moment that is over** (started, refused, or still
not there when `-freeze-timeout` has passed, three seconds counted from the
moment the freeze is asked for), **and a start that failed leaves nothing on
the source.**

A checkpoint holds no data. What a sync copies is fixed by the backup job, when
the job starts. So vmsync starts the job and makes the checkpoint in one
libvirt call, and freezes the guest around that call only.

Whether the copy is the frozen disk cannot be seen from a harness: the order
that gets it right and the order that gets it wrong differ by what a guest
writes within a few milliseconds. vmsync's own tests pin that order
(`cmd/vmsync/frozenstartwiring_test.go`, `cmd/vmsync/sourcefreeze_test.go`).
This stage looks at what the guest and the source are left with, using six
faults:

| phase | `-test=` | what must hold |
|---|---|---|
| 32a | `stall-after-backup-start` | while the run stands still, the source shows a backup job carrying this run's mark, for a checkpoint this run made, and the guest is already thawed. The run then completes and verifies |
| 32b | `fail-backup-start` | the run fails. The guest is thawed before anything is cleaned up, no backup job and no checkpoint of that run stay on the source, and the next sync is incremental and verifies |
| 32c | `slow-backup-start` | the run gives up. The guest is thawed within three seconds of its freeze being asked for, the source is left as in 32b, and the next sync is incremental and verifies |
| 32d | `slow-freeze`, with `-freeze-timeout 1` | the run gives up after one second, without starting a backup job. The guest is thawed as soon as its late freeze answers, the source is left as in 32b, and the next sync is incremental and verifies |
| 32e | `late-freeze-answer`, with `-freeze-timeout 1` | the run gives up on a freeze it never hears of in time, and leaves a thaw with libvirt. That thaw gives the guest back within four seconds of its freeze, the source is left as in 32b, and the next sync is incremental and verifies |
| 32f | `stalled-log` | the run's log takes nothing for six seconds from the moment the guest is frozen. The guest is thawed within a second all the same, and the run completes and verifies |
| 32g | `slow-backup-start`, with the run's connection to the source closed meanwhile | the guest's own agent says it is thawed after the run, and the run says it thawed the guest on a new connection. The source is left as in 32b, and the next sync is incremental and verifies |

**A guest without an agent cannot be frozen.** The checks about the thaw, and
the limit of 32c, are recorded as `N/A` there, and everything else still runs.
32c, 32e, 32f and 32g say nothing without a guest agent.

The first three faults take effect once libvirt has accepted the start; the
fourth right before the freeze is asked for; the fifth and the sixth right
after it has taken. 32e keeps the guest frozen for about three seconds, which
is the longest this stage holds it.

**How the stage reads a thaw.** vmsync writes nothing to its log from the
freeze to the thaw, because a log write waits for as long as whatever reads
the log does not read. What tells that a guest was frozen and thawed is the
one line written once the thaw has answered, *the source filesystems were
frozen and are thawed again*, which carries how long the guest was kept
(`freeze_to_thaw_ms`). 32c and 32d read that figure. 32f is what the silence is
for: under its fault a line written with the guest frozen keeps it frozen for
six seconds. Its clock is the log itself, since a line carries the moment vmsync
asked for it to be written, also when it got through later.

32e shows that vmsync leaves the thaw. That libvirt keeps such a thaw waiting
behind a freeze for thirty seconds, and runs it for a client that has gone,
is libvirt's own behaviour: it was measured once on a guest whose freeze took
45 seconds, and is not something a bench can stage on a healthy guest.

**32g closes the run's connection to the source while the guest is frozen.**
vmsync thaws over the connection it opened, and a closed connection does not
come back: a thaw asked on it fails however often it is asked, so vmsync asks
again on a new one. What closes a run's connection is a restart of the libvirt
daemon, which the bench cannot do to a hypervisor that is in use. It has the
daemon close that one connection instead, with `virt-admin client-disconnect`,
which the run cannot tell from a restart. The run is found among the daemon's
clients by its process, the one started with `-test=slow-backup-start`, and no
other client is touched. The fault only holds the guest frozen long enough for
this, as in 32c.

The verdict comes from the guest's own agent (`guest-fsfreeze-status`), not
from what the run says: a guest that is not thawed fails the phase whatever
else happened, and the stage then thaws it itself. 32g is recorded as `N/A`
where it cannot be staged: `virt-admin` is missing or reaches no daemon, the
source is not on this machine (`SOURCE_URI` is not `qemu:///system` or
`qemu:///session`), or the connection was closed only after the guest had
been thawed. It does not show the other half of a restart, a daemon that has
the guest back before it has the guest's agent back: that is covered by
vmsync's own tests (`pkg/libvirtsync/thawfs_test.go`) and was measured on a
daemon that was really ended.

It needs `TAMPER_DISK_DEV` (the disk whose export tells whose backup job is
running), a running source and a shut-off target, and it stands down when a
backup job is already running on the source. About two and a half minutes.

```bash
./bench.sh --stages frozen-start
```

### Stage 31 (`relay-keepalive`), opt-in — the source relay is still there for the verify

The claim: **a verify still reaches the source after a wait longer than the
source relay's idle lease**, without `-use-ssh` and with it.

vmsync runs a relay on the source host when it reaches that host over ssh and
the transfer is bridged (`-compress` or `-netbuffer`). The relay ends itself
when nothing has connected to it for fifteen minutes. The verify needs it again
after the target has hashed and committed what was copied, and on a large disk
that takes longer. vmsync therefore connects to the relay every 45 seconds.

No bench disk makes that wait, so the stage has vmsync make it.
`-test=relay-gap` starts the source relay with a two-minute lease and waits 170
seconds between the commit and the verify. The keepalive keeps its real period.

| the run | what it has to show |
| --- | --- |
| `-compress -verify=fast`, the keepalive straight to the source's bridge port | the sync and its verify succeed; the run waited longer than the lease; **every** qcow2 disk of the domain was verified after the wait; no keepalive went unanswered |
| the same with `-use-ssh`, the keepalive through the ssh connection | the same four |
| an ordinary sync from the usual source URI | it is incremental: the two runs above each left a checkpoint it can extend |

A vmsync whose keepalive does not reach the relay fails the first row of the run
concerned, with *connect source nbd ... server disconnected*.

`-use-ssh` carries the bridge through ssh port forwarding. Where the source's
sshd refuses that (`AllowTcpForwarding no`, or `restrict` / `no-port-forwarding`
on the key), vmsync refuses the run before it copies anything. That is the rig's
answer and not vmsync's, so the four checks of that run are recorded as skipped,
under their own names, and the stage's verdict says how many were.

**The machine that runs the bench has to reach the source host over ssh, and
when it is the source host, that means reaching itself.** A harness on the
source host uses `SOURCE_URI=qemu:///system`, and vmsync then has no relay on
the source at all. Set `SOURCE_SSH_URI` in `bench.conf` to the same libvirt
over ssh:

```sh
SOURCE_SSH_URI="qemu+ssh://root@source-host.example.org/system"
```

When `SOURCE_URI` is an ssh URI already, it is used and nothing has to be set.

Two things open that ssh connection, each in its own way, and both have to get
through without a prompt:

| who connects | how | what has to be in place on the source host |
| --- | --- | --- |
| libvirt, for the `qemu+ssh://` URI | the system `ssh` client, as the user in the URI, with the keys and `~/.ssh/config` of the account that runs the bench | one of those keys in that user's `authorized_keys`, and the host's own key already in the account's `known_hosts` |
| vmsync, for its commands on the source and for `-use-ssh` | its own ssh client, with `SSH_USER`, `SSH_KEY`, `SSH_PORT` and `SSH_KNOWN_HOSTS` from `bench.conf`, the same ones it reaches the target with. `SSH_USER` comes before the user in the URI. It offers `SSH_KEY`, and the keys of an ssh-agent when there is one, and **no other key of the account** | that key in that user's `authorized_keys`, and the host's own key in that known-hosts file (`~/.ssh/known_hosts` when `SSH_KNOWN_HOSTS` is empty) |

On a harness that runs on the source host, both lines describe the machine
logging in to itself: its own public key in its own `authorized_keys`, and its
own host key in its own `known_hosts`.

**`ssh root@source-host` getting through does not show that vmsync will.** The
`ssh` command tries the key it is given and then the account's other keys.
vmsync offers `SSH_KEY` alone. A bench that reaches its target with a key made
for the target usually has that key in the target's `authorized_keys` and not
in the source's, and vmsync then ends with *connect ssh for source ... unable to
authenticate* on a host `ssh` logs in to. Put the public half of `SSH_KEY` in
`authorized_keys` on the source host, as `SSH_USER`:

```sh
ssh-keygen -y -f /root/.ssh/id_vmsync_bench >> /root/.ssh/authorized_keys
```

Check both connections before a run, with the values of `bench.conf` in place
of these. The second command gives `ssh` nothing but that one key, which is
what makes it answer for vmsync:

```sh
virsh -c "qemu+ssh://root@source-host.example.org/system" list --all
ssh -F /dev/null -o BatchMode=yes -o IdentitiesOnly=yes -i /root/.ssh/id_vmsync_bench -p 22 root@source-host.example.org true
```

The source host also needs `vmsync-bridge-helper` at `BRIDGE_HELPER_PATH`, as
the target does: the relay is that binary.

The stage asks for each of these before its first sync and stands down, naming
the one that is missing: no ssh URI, libvirt not reaching the source by it, ssh
to the source host not connecting, or no helper there. Whether vmsync itself
can log in is something only vmsync can say, so that one is read off the first
run: when it ends on *connect ssh for source*, the stage stands down there and
says which key was offered. It takes about three minutes a run, six in all.

### Stage 30 (`source-job`), opt-in — whose backup job is it

The claim: **vmsync aborts the backup job of a vmsync that died on this machine,
and no other job.** libvirt runs one backup per domain and ends whatever is
running without asking whose it is.

The stage starts three backup jobs on the source, one after the other, through
`virsh`. They differ only in their export name, which is what vmsync marks its
own jobs with.

| the job on the source | what vmsync has to do |
| --- | --- |
| another tool's | stand down with exit 75, under `-reinit` too, and leave the job running |
| marked by a vmsync on another machine | stand down with exit 75 and name that machine. The run lock is a local file, so it cannot say whether that vmsync is alive |
| marked by this machine | abort it, say so, and carry on **incrementally** |

It stands down if a backup is already running on the source, since that one may
be real.

It then plants the other thing a backup tool leaves on the source: a checkpoint.
libvirt links every new checkpoint to whichever one was created last, so the
planted one ends up between the checkpoint of the last good sync and the one the
next sync creates. That sync is made to fail after its copy
(`-test=failure-define`), which leaves both of vmsync's checkpoints on the
source.

| what is on the source | what vmsync has to do |
| --- | --- |
| another tool's checkpoint between two of vmsync's | find the newer of its two through it, undo the failed run and sync **incrementally** |

Without that, the two look like two ends of the chain and every sync is refused
until somebody runs `-reinit`. The row is skipped, not failed, when libvirt did
not put the planted checkpoint between the two. The planted checkpoint is
deleted on the way out.

### Stage 29 (`no-helper`), opt-in — syncing with no `vmsync-bridge-helper`

The claim: **vmsync is usable on an estate that has not deployed the helper**,
and is honest about what that costs.

`cmd/vmsync/helperrefusal.go` keeps the list of what the helper is for — six
things refused without it, two more that degrade. The pre-commit integrity
check is the one that is **on by default**, so it is the one a helperless
estate meets first, and whether its refusal hands the decision over or takes
it is the difference between "vmsync needs a binary on every target" and "pass
`-no-checksum`".

The stage points `-bridge-helper-path` at a path that cannot exist rather than
moving the real binary, so a run that dies midway leaves the rig untouched.

| check | what the answer decides |
| --- | --- |
| **a sync with no helper and no `-no-checksum` is refused**, and the helper is what ended the run | that the check cannot be skipped silently. Two greps, not one: a message that appears in a log is not the same as the message that stopped the run |
| the refusal names the integrity check, `-no-checksum`, both bridge flags as still refused, and the unsupervised/unleased costs | four claims, four checks. An operator reading this line is deciding whether to deploy a binary to every target they own, and a refusal that states part of the picture has made that decision while claiming to hand it over |
| **`-no-checksum` then syncs with no helper at all**, and really takes the full copy `-reinit` asks for | that the way past the refusal is not a dead end. Without this the refusal is advice nobody has checked |
| and a **second** helperless sync succeeds and is **incremental** | that the baseline is continuable. The checkpoint is written by the same run that copies, so a run that copied and failed to record looks identical until the next one — a helperless estate would re-copy every disk on every run while reporting success |
| both degradations are **announced**: `UNSUPERVISED` and `run lock is NOT leased` | the half that cannot be inferred from behaviour. A wedged target command parks the run with no symptom on this side, and an unleased lock looks exactly like a leased one until the host dies, so the log line is the only thing that tells anyone afterwards which kind of run it was |
| **and `-no-checksum` does *not* silence supervision** on a target that *does* have the helper | the mirror, and the reason vmsync's helper probe runs on every path. Supervision has nothing to do with checksums. Two one-sided pins would both pass against a vmsync that never prints the line; the pair cannot |

Stage 13g covers the *other* refusal — the one a **bridged** run gets from
`nbdbridge.CheckRemote`. This stage is about running with no bridging at all,
which is the configuration a helperless estate actually has.

Its syncs go through `nobridge_sync`, which is `bench_sync` with
`-compress`/`-netbuffer`/`-use-ssh` filtered out of `BENCH_SYNC_ARGS` and
everything else kept: those flags need the very binary this stage removes, and
`-no-checksum` does not get past *their* refusal — so inheriting one would make
every run here fail for the wrong reason while the stage still saw a refusal
and still passed.

Measured on npftest: **14 of 14 checks pass**. 29d skips cleanly on a target
that has no helper to compare against — which is itself the configuration
29a–c test.

## Files

- `bench.sh` — the driver.
- `selftest.sh` — the parts of the driver that need no hardware: the verdict
  arithmetic, the orphan-export sweep's safety rules and the orphan planter's
  six outcomes, each extracted from `bench.sh` itself and driven against stubs.
  Exits non-zero on any failure, so it can go in front of a bench run.
- `bench.conf.example` — config template; copy to `bench.conf` (gitignored).
- `scenarios.conf` — the Stage 1 transport matrix; edit freely.
- `lib/common.sh` — shared shell helpers (logging, ssh/virsh wrappers,
  Prometheus textfile parsing).

## A note on how this was built

This harness was written by an AI assistant from a careful reading of
vmsync's own CLI flag parsing and Prometheus metrics code, but it has
**not been run against a real vmsync/libvirt environment** (no such
environment was available while writing it). Review the generated `vmsync`
command lines with `--dry-run` before trusting it on real infrastructure,
and expect to need small fixes for whatever is specific to your actual
environment (exact `qemu-io` behavior/version, SSH configuration quirks,
etc.).
