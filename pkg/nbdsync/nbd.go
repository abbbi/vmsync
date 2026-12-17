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

package nbdsync

import (
	"bytes"
	"context"
	"errors"
	"fmt"

	"sort"
	"strconv"
	"time"

	"vmsync/pkg/blockdigest"
	"vmsync/pkg/trace"

	nbd "libguestfs.org/libnbd"
)

// defaultMaxBufferSize is the read/write chunk size CopyExtentsTCP falls
// back to when neither NBD server advertises a maximum block size (see its
// use below). 1MiB is a conservative, well-tested chunk size for block
// copies -- large enough to avoid per-chunk overhead dominating, small
// enough that even the default -io-depth (8 chunks in flight) stays at a
// modest 8MiB of buffer memory.
const defaultMaxBufferSize = 1024 * 1024

// maxNegotiatedBufferSize hard-caps whatever negotiateBufferSize would
// otherwise pick from a server's advertised maximum block size. Without
// this, a misconfigured or buggy remote NBD server -- inherently the
// untrusted side of a connection vmsync can reach over SSH to a separate
// host it doesn't control -- advertising an unrealistically large maximum
// block size would make every one of ioDepth's AIO buffers allocate at
// that size: a cgo call into libnbd's native allocator, not Go's own, so a
// failure there (malloc returning NULL, or the OS's OOM-killer stepping in
// once the process actually touches that much memory) aborts the whole
// process immediately, mid-sync, with no Go-level panic/recover able to
// catch it and no chance to clean up. 32MiB comfortably covers every real
// qemu-nbd maximum block size seen in practice while keeping ioDepth *
// bufferSize's worst case bounded to a sane figure (256MiB at the default
// -io-depth of 8) regardless of what any server, well-behaved or not,
// claims to support.
const maxNegotiatedBufferSize = 32 * 1024 * 1024

// clampBufferSize caps size at limit, leaving it unchanged when it's
// already within bounds. Extracted from negotiateBufferSize purely so this
// specific safety cap is directly testable without a live NBD connection.
func clampBufferSize(size, limit uint64) uint64 {
	if size > limit {
		return limit
	}
	return size
}

// noProgressTimeout bounds how long CopyExtentsTCP's and compareTCP's AIO
// pipelines will run without a single read or write completing anywhere
// before concluding the connection is stuck rather than merely slow. A
// half-open TCP connection -- the remote end vanished without a FIN/RST,
// e.g. behind a NAT/firewall that silently dropped the mapping, or after a
// hard network partition -- leaves every in-flight command pending forever:
// Poll never errors and AioCommandCompleted never returns done, so nothing
// in either pipeline would otherwise ever notice. Left unbounded, this
// spins the calling goroutine forever while holding the source's
// block-copy backup job open, blocking any future checkpoint or reinit
// against that domain until the process is killed by hand.
//
// THREE MINUTES, which is the same bound vmsync-bridge-helper applies to a
// target command that stops making progress (cmd/vmsync:
// targetCommandStallAfter, three beats of trace.ProgressInterval). They
// guard different phases of the same run -- the helper watches a command
// while it starts an export, this watches the data path once that export
// is serving -- and they ask the identical question: is anything still
// happening. Two different answers to one question is a number somebody
// has to look up before they can read a log; one answer is a thing they
// learn once.
//
// It was 120s, chosen on its own as "generous enough to tolerate one
// genuinely slow chunk, even a full negotiated buffer over a
// heavily-compressed high-latency link". Three minutes is more generous
// still, and the cost of the extra minute is one minute later before a
// half-open connection is reported -- against a bound that now matches the
// only other progress bound in the tool.
//
// WRITTEN AS THE SAME EXPRESSION, not as the same number, and that is the
// point of doing it this way. `3 * trace.ProgressInterval` is exactly what
// targetCommandStallAfter says, so the two cannot drift apart by somebody
// tuning one of them: changing the interval moves both, and changing this
// multiplier is a visible disagreement with the other rather than a
// silent one. Equal literals would have been equal only until the next
// time somebody had a reason to touch one.
const noProgressTimeout = 3 * trace.ProgressInterval

// stalled reports whether more than timeout has elapsed since lastProgress.
// Extracted so the exact boundary (>= timeout, not >) is directly testable
// without needing a real, artificially-stuck NBD connection.
func stalled(lastProgress, now time.Time, timeout time.Duration) bool {
	return now.Sub(lastProgress) >= timeout
}

// progressLogInterval is how often the copy and compare pipelines report how
// far along they are.
//
// One shared constant so the two cannot drift apart: an operator watching a
// sync should not have to learn that one phase reports every second and the
// next says nothing for half an hour.
//
// A minute rather than a second. These runs are measured in tens of minutes
// against multi-gigabyte disks, so per-second lines are not progress -- they
// are thousands of entries that push everything else out of a journal and
// make the log unreadable exactly when something has gone wrong and somebody
// is reading it. A minute is frequent enough to tell "moving" from "wedged"
// (and noProgressTimeout above is what actually catches wedged),
// and rare enough that an hour-long sync leaves sixty lines.
// Defined in pkg/trace so vmsync-bridge-helper can report the target side of
// a digest exchange on the same cadence -- see trace.ProgressInterval.
const progressLogInterval = trace.ProgressInterval

// dueForProgressLog reports whether a progress line should be emitted now.
func dueForProgressLog(lastLog, now time.Time, done bool) bool {
	return trace.DueForProgress(lastLog, now, done)
}

type Extent struct {
	Offset uint64
	Length uint64
	Dirty  bool
	// Zero is NBD_STATE_ZERO: this range READS AS ZEROS. Only meaningful
	// for a base:allocation scan; always false for a dirty-bitmap one,
	// where bit 1 carries no such meaning.
	//
	// Deliberately distinct from !Dirty, which for base:allocation is
	// NBD_STATE_HOLE -- "not allocated". The two are not the same and
	// conflating them is unsafe: an unallocated cluster in a qcow2 that has
	// a BACKING FILE reads from that backing file, not zeros. Anything that
	// wants to skip a range on the grounds that both sides must be equal
	// needs ZERO, which is a protocol guarantee, not HOLE, which is a
	// statement about storage layout.
	Zero bool
}

func ChangedExtentsTCP(ctx context.Context, host string, port int, exportName, checkpointName string, incremental bool) ([]Extent, uint64, uint64, error) {
	if err := ctx.Err(); err != nil {
		return nil, 0, 0, err
	}
	trace.Info("nbd connect for extents", "host", host, "port", port, "export", exportName, "checkpoint", checkpointName, "incremental", incremental)
	h, err := nbd.Create()
	if err != nil {
		return nil, 0, 0, fmt.Errorf("create nbd handle: %w", err)
	}
	defer h.Close()

	ctxName := "base:allocation"
	if incremental {
		ctxName = "qemu:dirty-bitmap:" + checkpointName
	}
	if err := h.AddMetaContext(ctxName); err != nil {
		return nil, 0, 0, fmt.Errorf("add meta context %s: %w", ctxName, err)
	}
	if exportName != "" {
		if err := h.SetExportName(exportName); err != nil {
			return nil, 0, 0, fmt.Errorf("set export name %s: %w", exportName, err)
		}
	}
	if err := h.ConnectTcp(host, strconv.Itoa(port)); err != nil {
		return nil, 0, 0, fmt.Errorf("connect nbd tcp %s:%d: %w", host, port, err)
	}
	trace.Info("nbd connected for extent query", "export", exportName)

	size, err := h.GetSize()
	if err != nil {
		return nil, 0, 0, fmt.Errorf("nbd get size: %w", err)
	}
	trace.Info("nbd export size", "export", exportName, "bytes", size)

	req := uint64(4294967295)
	align := uint64(512)
	if min, err := h.GetBlockSize(nbd.SIZE_MINIMUM); err == nil && min > 0 {
		align = min
	}
	if align > 1 && req >= align {
		req = req - align + 1
	}
	var offset uint64
	var out []Extent
	lastProgress := uint64(0)
	var dirty uint64 = 0
	for offset < uint64(size) {
		select {
		case <-ctx.Done():
			return nil, 0, 0, fmt.Errorf("nbd extent scan cancelled at offset %d: %w", offset, ctx.Err())
		default:
		}

		chunk := req
		if remain := uint64(size) - offset; remain < chunk {
			chunk = remain
		}

		// describedEnd tracks how far the server's reply actually covered --
		// NBD_CMD_BLOCK_STATUS replies are explicitly allowed to describe
		// less than the requested range (e.g. a server-side limit on how
		// many extents fit in one reply), or for the final extent to run
		// past it. Advancing the scan by the raw requested chunk size
		// regardless would either silently drop whatever sub-range the
		// server declined to describe -- those bytes never re-queried and
		// never copied, with the run still reporting success -- or, in the
		// overrun case, re-query and duplicate a sub-range already
		// covered. See nextExtentScanOffset below.
		describedEnd := offset
		err = h.BlockStatus(chunk, offset, func(meta string, offs uint64, entries []uint32, cbErr *int) int {
			if cbErr != nil && *cbErr != 0 {
				return -1
			}
			if meta != ctxName {
				return 0
			}
			for i := 0; i+1 < len(entries); i += 2 {
				length := entries[i]
				flags := entries[i+1]
				data := isDirtyExtent(flags, incremental)
				if data {
					dirty++
				}
				out = append(out, Extent{
					Offset: offs,
					Length: uint64(length),
					Dirty:  data,
					Zero:   !incremental && flags&nbdStateZero != 0,
				})
				offs += uint64(length)
			}
			if offs > describedEnd {
				describedEnd = offs
			}
			return 0
		}, nil)
		if err != nil {
			return nil, 0, 0, fmt.Errorf("block status failed at %d: %w", offset, err)
		}
		offset, err = nextExtentScanOffset(offset, chunk, describedEnd)
		if err != nil {
			return nil, 0, 0, err
		}
		if offset-lastProgress >= 1024*1024*1024 || offset == uint64(size) {
			trace.Debug("nbd extent scan progress", "export", exportName, "offset", offset, "size", size)
			lastProgress = offset
		}
	}
	trace.Info("nbd extent scan complete", "export", exportName, "extents", len(out), "selected", dirty)
	return out, size, dirty, nil
}

// isDirtyExtent reports whether an NBD status flags value represents data
// that needs to be copied/compared. For the incremental (qemu:dirty-bitmap:)
// context, bit 0 (NBD_STATE_DIRTY) SET means "changed since the checkpoint".
// For the full (base:allocation) context, bit 0 (NBD_STATE_HOLE) CLEAR means
// "allocated, not a hole" -- tested as a mask against just that one bit,
// per the NBD spec's requirement that clients ignore status bits they don't
// recognize, rather than enumerating the full set of currently-known flag
// combinations (0=allocated, 1=hole, 2=allocated+zero, 3=hole+zero) and
// treating anything outside that set as skippable, which would silently
// drop real data behind any future or non-qemu server that ever sets an
// additional status bit on an otherwise-allocated, non-hole extent.
// NBD base:allocation status bits. Bit 0 is NBD_STATE_HOLE ("not
// allocated"), bit 1 is NBD_STATE_ZERO ("reads as zeros").
const (
	nbdStateHole uint32 = 1
	nbdStateZero uint32 = 2
)

// compareChunk is one unit of the compare pipeline's work.
type compareChunk struct {
	offset uint64
	length uint64
}

// allocationExtents asks an already-connected handle which of its ranges
// read as zeros, for planCompareChunks.
//
// Best-effort by design: it returns nil on any failure rather than an error.
// A server that does not advertise base:allocation, or a query that breaks,
// must cost the compare its optimisation and nothing else -- falling back to
// reading everything is always correct, and failing the verify because a
// metadata query did not work would turn a speed-up into an outage.
//
// The meta context has to be added BEFORE the connection is made, so the
// caller arms it at handle setup and this only reads the answer.
func allocationExtents(ctx context.Context, h *nbd.Libnbd, role string) []Extent {
	if err := ctx.Err(); err != nil {
		return nil
	}
	size, err := h.GetSize()
	if err != nil {
		trace.Debug("nbd compare: no allocation map, comparing everything", "side", role, "error", err)
		return nil
	}
	var out []Extent
	var offset uint64
	req := uint64(4294967295)
	for offset < size {
		chunk := req
		if remain := size - offset; remain < chunk {
			chunk = remain
		}
		describedEnd := offset
		err := h.BlockStatus(chunk, offset, func(meta string, offs uint64, entries []uint32, cbErr *int) int {
			if cbErr != nil && *cbErr != 0 {
				return -1
			}
			if meta != "base:allocation" {
				return 0
			}
			for i := 0; i+1 < len(entries); i += 2 {
				length, flags := entries[i], entries[i+1]
				out = append(out, Extent{
					Offset: offs,
					Length: uint64(length),
					Dirty:  flags&nbdStateHole == 0,
					Zero:   flags&nbdStateZero != 0,
				})
				offs += uint64(length)
			}
			if offs > describedEnd {
				describedEnd = offs
			}
			return 0
		}, nil)
		if err != nil {
			trace.Debug("nbd compare: allocation query failed, comparing everything from here", "side", role, "offset", offset, "error", err)
			return nil
		}
		next, err := nextExtentScanOffset(offset, chunk, describedEnd)
		if err != nil {
			trace.Debug("nbd compare: allocation query stalled, comparing everything", "side", role, "error", err)
			return nil
		}
		offset = next
	}
	return out
}

// warnIfNoAllocationMap says so when a side will not report base:allocation,
// and says nothing when it will.
//
// Silence-when-healthy is deliberate: a line per side per disk per run, on a
// 46-VM estate, is noise that teaches an operator to skim. The only
// interesting state is the expensive one, and it is expensive in a way that
// otherwise shows up as "the verify is taking hours" with no reason attached.
//
// A failed query is reported too, rather than being taken as "no map": the
// consequence is identical (everything gets hashed) but the cause is not, and
// a handle that cannot answer a question about itself is a different problem
// from a server that simply does not offer the context.
func warnIfNoAllocationMap(h *nbd.Libnbd, role string) {
	ok, err := h.CanMetaContext("base:allocation")
	switch {
	case err != nil:
		trace.Warning("could not ask this side whether it reports an allocation map, so every range will be hashed",
			"side", role, "error", err)
	case !ok:
		trace.Warning("this side does not report base:allocation, so ranges that read as zeros on BOTH sides cannot be skipped and the whole disk will be hashed",
			"side", role)
	}
}

// zeroRanges reduces a base:allocation scan to just the ranges that READ AS
// ZEROS, coalescing anything adjacent so the caller's overlap test stays
// cheap. Ranges are returned in offset order, which is the order the scan
// produces them in.
func zeroRanges(extents []Extent) []Extent {
	var out []Extent
	for _, e := range extents {
		if !e.Zero || e.Length == 0 {
			continue
		}
		if n := len(out); n > 0 && out[n-1].Offset+out[n-1].Length == e.Offset {
			out[n-1].Length += e.Length
			continue
		}
		out = append(out, Extent{Offset: e.Offset, Length: e.Length, Zero: true})
	}
	return out
}

// minSkipBytes is the smallest both-zero run worth interrupting a read for.
//
// Every skip costs an extra chunk boundary: one more pipeline slot cycle and
// one more AIO buffer. Below roughly a megabyte the read being avoided is
// smaller than that overhead, and a fragmented image can have hundreds of
// tiny holes -- disk1 of a real test VM has eleven 64 KiB holes inside a
// single megabyte. Splitting on each of those would cost more than reading
// straight through them.
const minSkipBytes = 1 << 20

// intersectRanges returns what BOTH inputs cover. Both must be offset-ordered
// and non-overlapping, which is what zeroRanges produces.
func intersectRanges(a, b []Extent) []Extent {
	var out []Extent
	i, j := 0, 0
	for i < len(a) && j < len(b) {
		aStart, aEnd := a[i].Offset, a[i].Offset+a[i].Length
		bStart, bEnd := b[j].Offset, b[j].Offset+b[j].Length
		start, end := max(aStart, bStart), min(aEnd, bEnd)
		if start < end {
			out = append(out, Extent{Offset: start, Length: end - start, Zero: true})
		}
		if aEnd < bEnd {
			i++
		} else {
			j++
		}
	}
	return out
}

// planCompareChunks decides what the compare actually has to read: the whole
// image, minus the runs that read as zeros on BOTH sides.
//
// Built from the DATA rather than by filtering a fixed grid, which is the
// difference between useful and nearly useless on a sparse disk. A grid drops
// only chunks that are entirely zero, so one 64 KiB run of data keeps a whole
// 32 MiB chunk alive: a real 10 GiB replica holding 3 MiB of data still had
// 192 MiB read. Chunking the non-zero regions instead reads the 3 MiB.
//
// Why skipping is safe: NBD_STATE_ZERO is the server's assertion that a range
// reads as zeros. Where both servers assert it, the two sides are equal by
// construction, and reading them would be pulling two identical runs of zeros
// across a network to discover that.
//
// Why NOT NBD_STATE_HOLE, which is the more obvious signal: a hole says
// "unallocated", and an unallocated cluster in a qcow2 that has a backing
// file reads the BACKING FILE. Two images could both report a hole over a
// range and genuinely differ, so skipping on HOLE would be a verify that
// passes silently over exactly the corruption it exists to find. In practice
// qemu sets ZERO alongside HOLE for these images -- verified against real
// qemu-img map output -- so the strict test costs nothing.
//
// Either side reporting nothing (a server that does not advertise
// base:allocation, or a query that failed) degrades to comparing everything:
// the old behaviour, always correct.
func planCompareChunks(size, bufferSize, minSkip uint64, aZero, bZero []Extent) (chunks []compareChunk, skipped uint64) {
	if bufferSize == 0 || size == 0 {
		return nil, 0
	}

	// Only runs big enough to be worth a boundary.
	var skips []Extent
	for _, r := range intersectRanges(aZero, bZero) {
		if r.Length >= minSkip {
			skips = append(skips, r)
		}
	}

	emit := func(from, to uint64) {
		for from < to {
			step := bufferSize
			if remain := to - from; remain < step {
				step = remain
			}
			chunks = append(chunks, compareChunk{offset: from, length: step})
			from += step
		}
	}

	pos := uint64(0)
	for _, s := range skips {
		start, end := s.Offset, s.Offset+s.Length
		if end > size {
			end = size
		}
		if start < pos {
			start = pos
		}
		if start >= end {
			continue
		}
		if start > pos {
			emit(pos, start)
		}
		skipped += end - start
		pos = end
	}
	if pos < size {
		emit(pos, size)
	}
	return chunks, skipped
}

func isDirtyExtent(flags uint32, incremental bool) bool {
	if incremental {
		// qemu:dirty-bitmap: bit 0 set means "dirty".
		return flags&1 != 0
	}
	// base:allocation: bit 0 is NBD_STATE_HOLE, so NOT set means allocated
	// data that has to be copied. Note this is HOLE, not ZERO -- see
	// Extent.Zero for why the two must not be conflated.
	return flags&nbdStateHole == 0
}

// nextExtentScanOffset decides the next BLOCK_STATUS query offset after a
// call that requested [requestedOffset, requestedOffset+requestedChunk) and
// whose reply actually covered up to describedEnd. describedEnd <=
// requestedOffset means the reply covered nothing at all (matched no
// context, or reported zero extents) -- reported as an error rather than
// silently continuing, which would otherwise either spin forever (if the
// offset never advances) or, with a blind requestedChunk advance, skip an
// arbitrary amount of the disk without anyone ever knowing.
func nextExtentScanOffset(requestedOffset, requestedChunk, describedEnd uint64) (uint64, error) {
	if describedEnd <= requestedOffset {
		return 0, fmt.Errorf("nbd block status made no progress at offset %d (requested %d bytes, server described none)", requestedOffset, requestedChunk)
	}
	return describedEnd, nil
}

// negotiateBufferSize picks the read/write chunk size to use between two
// already-connected NBD handles, from each side's advertised maximum block
// size (nbd.SIZE_MAXIMUM). GetBlockSize(SIZE_MAXIMUM) legitimately returns 0
// (no error) when a server doesn't advertise a maximum block size at all --
// "unconstrained", not "the limit is 0 bytes". Naively taking min() of the
// two raw values lets an unconstrained side's 0 silently override a REAL,
// smaller constraint the other side actually advertised (min(65536, 0) ==
// 0), discarding it entirely instead of respecting it -- and left
// unguarded altogether, a 0 buffer size makes a chunk-flattening loop spin
// forever (step stays 0, so offsets never advance) before a single byte is
// transferred. Only falls back to defaultMaxBufferSize when *both* sides
// are unconstrained; a real constraint from whichever side has one always
// wins over the other side's "no constraint" sentinel. The result is then
// run through clampBufferSize -- see maxNegotiatedBufferSize's own doc
// comment for why an advertised constraint is trusted to shrink the
// buffer but never to grow it past that cap. roleA/roleB label the trace
// output only (e.g. "src"/"dst" for a copy, "source"/"target" for a
// compare).
func negotiateBufferSize(a, b *nbd.Libnbd, roleA, roleB string) uint64 {
	maxA, _ := a.GetBlockSize(nbd.SIZE_MAXIMUM)
	trace.Debug(roleA+" block", "size", maxA)
	maxB, _ := b.GetBlockSize(nbd.SIZE_MAXIMUM)
	trace.Debug(roleB+" block", "size", maxB)
	bufferSize := min(maxA, maxB)
	switch {
	case maxA == 0 && maxB == 0:
		bufferSize = defaultMaxBufferSize
	case maxA == 0:
		bufferSize = maxB
	case maxB == 0:
		bufferSize = maxA
	}
	bufferSize = clampBufferSize(bufferSize, maxNegotiatedBufferSize)
	trace.Debug("use nbd buffer", "size", bufferSize)
	return bufferSize
}

// CopyExtentsTCP copies extents from src to dst, returning the number of
// bytes actually written even when it returns a non-nil error (best-effort,
// reflecting whatever was copied before the failure), so callers can still
// report partial progress (e.g. in metrics) on a failed sync. ioDepth is the
// number of read/write pairs kept in flight simultaneously (see the
// pipelining comment below); values less than 1 are clamped to 1.
//
// When collectDigests is set, every chunk read from the source is also
// hashed on its way past, and the digests come back as the second return
// value for the pre-commit integrity check to compare against the target.
// The cost is one pass of hashing over bytes already sitting in a buffer --
// no extra I/O, and at XXH64's ~13 GiB/s an order of magnitude clear of any
// link this runs over.
//
// The digest units are the copy's OWN chunks, deliberately, rather than a
// fixed grid. Chunks are buffer_size-capped within each extent and complete
// out of order under the pipeline below, so neither their boundaries nor
// their ordering line up with an absolute block grid. Re-chunking the copy
// onto such a grid would mean up to 32x more NBD requests (buffer_size is
// commonly 32 MiB against a 1 MiB grid) for no benefit, because the caller
// sends the target the explicit block list that comes back from here. With
// the boundaries stated rather than recomputed, there is no plan for the two
// sides to disagree about -- which is a stronger guarantee than both of them
// deriving a matching one, and it costs only a slightly longer request.
//
// Out-of-order completion is fine for the same reason: each chunk is hashed
// whole and independently, so nothing depends on the order they arrive in.
// The result is sorted by offset before returning.
func CopyExtentsTCP(ctx context.Context, srcHost string, srcPort int, srcExport string, dstHost string, dstPort int, dstExport string, extents []Extent, ioDepth int, collectDigests bool) (writtenBytes uint64, digests []blockdigest.Block, err error) {
	if err := ctx.Err(); err != nil {
		return 0, nil, err
	}
	src, err := nbd.Create()
	if err != nil {
		return 0, nil, fmt.Errorf("create source nbd handle: %w", err)
	}
	defer src.Close()

	dst, err := nbd.Create()
	if err != nil {
		return 0, nil, fmt.Errorf("create target nbd handle: %w", err)
	}
	defer dst.Close()

	if srcExport != "" {
		if err := src.SetExportName(srcExport); err != nil {
			return 0, nil, fmt.Errorf("set source export name %s: %w", srcExport, err)
		}
	}
	if err := src.ConnectTcp(srcHost, strconv.Itoa(srcPort)); err != nil {
		return 0, nil, fmt.Errorf("connect source nbd tcp %s:%d: %w", srcHost, srcPort, err)
	}

	// The target export is NAMED, exactly like the source one above, and
	// that is a safety property rather than symmetry. A port says only
	// "something is listening here"; an export name says "this is the export
	// I meant". Two runs that collide on a target port -- misconfigured to
	// the same base, or handed overlapping blocks by auto-allocation --
	// would otherwise have the loser connect to the winner's export and
	// write one VM's data into another VM's disk. With a name, the NBD
	// handshake itself refuses.
	if dstExport != "" {
		if err := dst.SetExportName(dstExport); err != nil {
			return 0, nil, fmt.Errorf("set target export name %s: %w", dstExport, err)
		}
	}
	if err := dst.ConnectTcp(dstHost, strconv.Itoa(dstPort)); err != nil {
		return 0, nil, fmt.Errorf("connect target nbd tcp %s:%d (export %q): %w", dstHost, dstPort, dstExport, err)
	}

	buffer_size := negotiateBufferSize(src, dst, "src", "dst")

	totalBytes := uint64(0)
	for _, ex := range extents {
		if ex.Dirty && ex.Length > 0 {
			totalBytes += ex.Length
		}
	}

	// Flatten extents into a flat list of buffer_size-capped (offset, length)
	// chunks up front, so the pipeline below runs over one simple sequence
	// instead of juggling extent boundaries mid-flight.
	type copyChunk struct {
		offset uint64
		length uint64
	}
	var chunks []copyChunk
	for _, ex := range extents {
		if !ex.Dirty || ex.Length == 0 {
			continue
		}
		remaining := ex.Length
		cur := ex.Offset
		for remaining > 0 {
			step := buffer_size
			if remaining < step {
				step = remaining
			}
			chunks = append(chunks, copyChunk{offset: cur, length: step})
			cur += step
			remaining -= step
		}
	}

	start := time.Now()
	lastLog := start
	// The byte count as of the last progress line, so the rate each line quotes
	// is the rate over that line's own interval. Paired with lastLog and moved
	// with it; see logProgress below for why the two must not drift apart.
	var lastBytes uint64
	lastProgress := start

	// Pipeline reads and writes instead of doing them strictly one at a time:
	// on local/low-latency links the dominant per-chunk cost isn't network
	// bandwidth, it's the round-trip itself (real disk I/O on both ends, NBD
	// protocol framing) -- a synchronous Pread-then-Pwrite loop pays that
	// cost twice, serially, per chunk. Keeping a window of ioDepth chunks
	// in-flight lets a chunk's write overlap with the next chunk's read,
	// hiding one side's latency behind the other's.
	pipelineDepth := ioDepth
	if pipelineDepth < 1 {
		pipelineDepth = 1
	}

	const (
		slotFree = iota
		slotReading
		slotWriting
	)
	type slot struct {
		state  int
		buf    nbd.AioBuffer
		offset uint64
		length uint64
		cookie uint64
		opErr  int
	}
	slots := make([]slot, pipelineDepth)

	nextChunk := 0
	reading, writing := 0, 0

	// at and done are the caller's, not derived here, and that is the whole
	// point of the shape. The completion line used to be triggered from inside
	// the copy loop by writtenBytes == totalBytes, which fires when the last
	// chunk is CREDITED -- before the drain and before dst.Flush, the call that
	// makes 9 GB durable on the target. The average it printed was therefore
	// measured over a shorter span than the "nbd copy complete" line below it,
	// and the two disagreed by the flush: 201.65 against 199.93 MiB/s on one
	// real run. Two lines, one instant apart, both claiming to be the average of
	// the same copy.
	//
	// So the completion line is emitted once, after the flush, from the same
	// time.Time that line uses. Throughput that stops at the last credited chunk
	// is optimistic by exactly the time it took to make the data safe, which for
	// a DR tool is the part that counts.
	logProgress := func(at time.Time, done bool) {
		if !dueForProgressLog(lastLog, at, done) {
			return
		}
		percent := 100.0
		if totalBytes > 0 {
			percent = (float64(writtenBytes) / float64(totalBytes)) * 100.0
		}
		rate := trace.ProgressRate(writtenBytes, lastBytes, start, lastLog, at, done)
		trace.Info(fmt.Sprintf("nbd: copy progress (%s)  %.2f%% (%d/%d bytes) %s", srcExport, percent, writtenBytes, totalBytes, rate))
		// Together, always: trace.ProgressRate's doc says what a half-advanced pair
		// does to every line after it.
		lastLog, lastBytes = at, writtenBytes
	}

	// copyErr carries an abort reason out of the loop below instead of
	// returning directly from inside it, so every exit path -- normal
	// completion or an aborted one -- flows through the drain step right
	// after the loop before this function returns. That matters because
	// libnbd requires a buffer passed to AioPread/AioPwrite to stay valid
	// until its command is confirmed complete (AioCommandCompleted); on an
	// early abort, other slots can still have genuinely in-flight commands,
	// and freeing their buffers immediately (as an old version of this
	// function did, relying on a deferred cleanup that ran before the
	// connections were even closed) is a use-after-free race against
	// whatever libnbd is still doing with that memory.
	var copyErr error

copyLoop:
	for nextChunk < len(chunks) || reading > 0 || writing > 0 {
		select {
		case <-ctx.Done():
			copyErr = fmt.Errorf("nbd copy cancelled: %w", ctx.Err())
			break copyLoop
		default:
		}
		if stalled(lastProgress, time.Now(), noProgressTimeout) {
			copyErr = fmt.Errorf("nbd copy stalled: no read or write completed in over %s -- source or target connection may be half-open", noProgressTimeout)
			break copyLoop
		}

		// Fill any free slot with the next chunk's read.
		for i := range slots {
			if slots[i].state != slotFree || nextChunk >= len(chunks) {
				continue
			}
			c := chunks[nextChunk]
			nextChunk++
			idx := i
			slots[idx].buf = nbd.MakeAioBuffer(uint(c.length))
			slots[idx].offset = c.offset
			slots[idx].length = c.length
			slots[idx].opErr = 0
			cookie, err := src.AioPread(slots[idx].buf, c.offset, &nbd.AioPreadOptargs{
				CompletionCallbackSet: true,
				CompletionCallback: func(errp *int) int {
					if errp != nil {
						slots[idx].opErr = *errp
					}
					return 0
				},
			})
			if err != nil {
				// Never actually issued -- libnbd never took ownership of
				// this buffer, so freeing it immediately (rather than via
				// the drain below) is safe.
				slots[idx].buf.Free()
				copyErr = fmt.Errorf("source nbd aio_pread offset=%d len=%d: %w", c.offset, c.length, err)
				break copyLoop
			}
			slots[idx].cookie = cookie
			slots[idx].state = slotReading
			reading++
		}

		if reading > 0 {
			if _, err := src.Poll(10); err != nil {
				copyErr = fmt.Errorf("source nbd poll: %w", err)
				break copyLoop
			}
		}
		if writing > 0 {
			if _, err := dst.Poll(10); err != nil {
				copyErr = fmt.Errorf("target nbd poll: %w", err)
				break copyLoop
			}
		}

		// Reads that finished: check their result, then hand the same
		// buffer straight to the target write (no Go-side copy needed).
		for i := range slots {
			if slots[i].state != slotReading {
				continue
			}
			done, err := src.AioCommandCompleted(slots[i].cookie)
			if err != nil {
				copyErr = fmt.Errorf("source nbd aio command check offset=%d: %w", slots[i].offset, err)
				break copyLoop
			}
			if !done {
				continue
			}
			lastProgress = time.Now()
			reading--
			if slots[i].opErr != 0 {
				// Confirmed complete (done == true) even though it failed,
				// so per libnbd's contract the buffer is safe to free now.
				slots[i].buf.Free()
				slots[i].state = slotFree
				copyErr = fmt.Errorf("source nbd pread offset=%d len=%d: errno %d", slots[i].offset, slots[i].length, slots[i].opErr)
				break copyLoop
			}
			// Hash the chunk here, in the window where the read is
			// confirmed complete and the write has not yet been issued.
			// That window is the only safe one: before it the buffer's
			// contents are undefined, and from AioPwrite onward libnbd owns
			// the buffer again until its own completion, so reading it then
			// would race whatever libnbd is doing with that memory.
			//
			// One chunk, one digest, hashed whole -- so it does not matter
			// that slots complete out of order.
			//
			// Slice() rather than any copying accessor, matching compareTCP's
			// own use below: it aliases libnbd's C buffer, so hashing adds no
			// memcpy of the delta on top of the copy that is already
			// happening.
			if collectDigests {
				digests = append(digests, blockdigest.Block{
					Offset: slots[i].offset,
					Length: slots[i].length,
					Digest: blockdigest.Sum(slots[i].buf.Slice()),
				})
			}
			idx := i
			slots[idx].opErr = 0
			cookie, err := dst.AioPwrite(slots[idx].buf, slots[idx].offset, &nbd.AioPwriteOptargs{
				CompletionCallbackSet: true,
				CompletionCallback: func(errp *int) int {
					if errp != nil {
						slots[idx].opErr = *errp
					}
					return 0
				},
			})
			if err != nil {
				// The read into this buffer already completed (just
				// confirmed above) and this write was never issued, so
				// libnbd holds no reference to the buffer either way --
				// freeing it now is safe.
				slots[idx].buf.Free()
				slots[idx].state = slotFree
				copyErr = fmt.Errorf("target nbd aio_pwrite offset=%d len=%d: %w", slots[idx].offset, slots[idx].length, err)
				break copyLoop
			}
			slots[idx].cookie = cookie
			slots[idx].state = slotWriting
			writing++
		}

		// Writes that finished: the chunk is now durable-pending on the
		// target (still needs the final dst.Flush below), free its buffer
		// and count it.
		for i := range slots {
			if slots[i].state != slotWriting {
				continue
			}
			done, err := dst.AioCommandCompleted(slots[i].cookie)
			if err != nil {
				copyErr = fmt.Errorf("target nbd aio command check offset=%d: %w", slots[i].offset, err)
				break copyLoop
			}
			if !done {
				continue
			}
			lastProgress = time.Now()
			writing--
			if slots[i].opErr != 0 {
				slots[i].buf.Free()
				slots[i].state = slotFree
				copyErr = fmt.Errorf("target nbd pwrite offset=%d len=%d: errno %d", slots[i].offset, slots[i].length, slots[i].opErr)
				break copyLoop
			}
			slots[i].buf.Free()
			slots[i].state = slotFree
			writtenBytes += slots[i].length
			// Periodic only. The completion line is emitted after the flush,
			// from the instant "nbd copy complete" measures to -- see
			// logProgress' own comment.
			logProgress(time.Now(), false)
		}
	}

	// Wait for every slot the loop above left in flight (slotReading or
	// slotWriting) to genuinely settle before touching its buffer -- this
	// is what makes the early-abort paths above safe, since none of them
	// free any OTHER slot's buffer themselves. Bounded so a truly dead
	// connection (where neither Poll nor AioCommandCompleted ever errors,
	// but nothing ever completes either) can't hang this function forever;
	// hitting a check error still frees the buffer, since libnbd itself
	// told us the command is over. Hitting the deadline does NOT free the
	// remaining buffers, though -- see the timeout branch below for why.
	drainDeadline := time.Now().Add(30 * time.Second)
	for {
		pending := false
		for i := range slots {
			if slots[i].state == slotFree {
				continue
			}
			h := src
			if slots[i].state == slotWriting {
				h = dst
			}
			done, derr := h.AioCommandCompleted(slots[i].cookie)
			if derr != nil {
				trace.Warning("nbd: could not confirm in-flight command completion during cleanup, freeing buffer anyway", "offset", slots[i].offset, "error", derr)
				slots[i].buf.Free()
				slots[i].state = slotFree
				continue
			}
			if done {
				// A write slot confirmed complete here genuinely landed on
				// the target -- the only reason its completion is being
				// observed here instead of the main loop above is that
				// copyLoop broke out (on some other slot's error) before
				// this one's own turn came up, not that anything is wrong
				// with this particular write. Credit it the same way the
				// main loop does, or writtenBytes silently undercounts real
				// progress on a failed sync, contradicting this function's
				// own documented contract. A slotReading completion has
				// nothing to credit -- its write was never even issued.
				if slots[i].state == slotWriting && slots[i].opErr == 0 {
					writtenBytes += slots[i].length
				}
				slots[i].buf.Free()
				slots[i].state = slotFree
				continue
			}
			pending = true
		}
		if !pending {
			break
		}
		if time.Now().After(drainDeadline) {
			// Do NOT free these buffers. Reaching the deadline means
			// AioCommandCompleted never confirmed one way or the other --
			// libnbd's C side may still consider this buffer live, still
			// waiting on a connection that's very slow rather than
			// genuinely dead. Freeing it here and having the command
			// actually complete afterward would be a native use-after-free
			// the moment libnbd writes the result into memory Go has
			// already released. Abandoning (leaking) these few in-flight
			// buffers is the safe tradeoff: this function is about to
			// return a fatal error either way, ending the sync this
			// connection belongs to, so the leak's lifetime is bounded by
			// however much longer the process keeps running.
			trace.Warning("nbd: timed out waiting for in-flight commands to settle during cleanup, abandoning remaining buffers without freeing them to avoid a use-after-free if they later complete")
			for i := range slots {
				slots[i].state = slotFree
			}
			break
		}
		src.Poll(10)
		dst.Poll(10)
	}

	if copyErr != nil {
		// Digests from a failed copy describe an incomplete write and must
		// never be compared against anything -- returning them would invite
		// a caller to treat a partial plan as a verdict. The caller is about
		// to fail the run regardless; writtenBytes is still reported because
		// metrics document partial progress, but a digest list only means
		// something when the copy it describes finished.
		return writtenBytes, nil, copyErr
	}

	if err := dst.Flush(nil); err != nil {
		return writtenBytes, nil, fmt.Errorf("flush target nbd: %w", err)
	}

	// Sorted by offset so the request the caller sends is in a stable,
	// readable order -- the pipeline completes chunks out of order, and a
	// digest list that shuffles run to run would be needlessly hard to
	// compare by eye in a log.
	if collectDigests {
		sort.Slice(digests, func(i, j int) bool { return digests[i].Offset < digests[j].Offset })
	}

	// ONE INSTANT for both completion lines. The progress line and this one are
	// the same measurement of the same copy, so they are taken from the same
	// time.Time rather than from two time.Now() calls a flush apart -- which is
	// what had them printing averages that disagreed.
	end := time.Now()
	logProgress(end, true)

	elapsed := end.Sub(start)
	avgMibPerSec := 0.0
	if elapsed.Seconds() > 0 {
		avgMibPerSec = (float64(writtenBytes) / (1024.0 * 1024.0)) / elapsed.Seconds()
	}
	trace.Info("nbd copy complete", "written_bytes", writtenBytes, "device", srcExport, "elapsed", elapsed.Round(time.Millisecond).String(), "avg_mib_per_sec", fmt.Sprintf("%.2f", avgMibPerSec))
	if collectDigests {
		trace.Info("nbd copy: source digests collected", "device", srcExport, "algo", blockdigest.DefaultAlgo, "blocks", len(digests), "bytes", blockdigest.TotalBytes(digests))
	}
	return writtenBytes, digests, nil
}

// CompareTCP does a full, byte-for-byte comparison of two NBD exports (a and
// b), pipelining ioDepth read pairs concurrently via libnbd's AIO API --
// the same approach CopyExtentsTCP uses for the copy direction, ported to a
// symmetric read/read/compare workload instead of read/write. This exists
// because qemu-img compare (the tool this replaces for -verify=fast)
// reads one chunk at a time, synchronously, on both images before advancing
// -- round-trip-latency-bound, not bandwidth-bound, so it can never benefit
// from vmsync's own compress/netbuffer bridge. Pipelining fixes that by
// keeping the link busy with multiple outstanding reads, which is also what
// then makes compression/buffering actually matter.
//
// Deliberately compares the *entire* [0, size) range, with no block-status-
// based skipping of regions unallocated on both sides (unlike qemu-img
// compare) -- correctness takes priority over matching that sparse-image
// shortcut. Returns nil only if every byte matches; otherwise a descriptive
// error, on the first mismatch this pipeline happens to detect -- under
// pipelining, chunks can complete out of order, so the reported offset is
// *a* mismatch, not necessarily the file's lowest-offset one.
//
// Unlike CopyExtentsTCP's single buffer per slot (a completed read's buffer
// flows straight into the write that reuses it), each slot here holds two
// independent buffers that must both be read before either can be freed --
// whichever side finishes first has to hold its buffer open, unread by the
// caller, until its pipeline partner also completes and the two can finally
// be compared. That doubles the memory footprint per slot relative to
// CopyExtentsTCP for the same ioDepth (2 * ioDepth * negotiated buffer
// size), which is why ioDepth isn't given a separate, larger default here.
func CompareTCP(ctx context.Context, aHost string, aPort int, aExport string, bHost string, bPort int, bExport string, ioDepth int) error {
	_, err := compareTCP(ctx, aHost, aPort, aExport, bHost, bPort, bExport, ioDepth, false)
	return err
}

// ErrImagesDiffer marks the one compare outcome that is a FINDING about the
// data rather than a failure to look at it: both sides were read and they do
// not match.
//
// Callers need to tell that apart from every other error a compare can
// return -- a connection that died, a stalled pipeline, a cancelled context
// -- because the two call for opposite responses. A compare that could not
// run is an infrastructure problem to retry; a compare that ran and found a
// difference is a replica to stop trusting, and must never be answered by
// automation that discards and recopies it. Only CompareTCP carries this;
// CompareTCPCollect returns its findings as data instead.
var ErrImagesDiffer = errors.New("images differ")

// ErrSizeMismatch marks a compare that could not start because the two
// exports are different sizes.
//
// SEPARATE FROM ErrImagesDiffer, and deliberately not wrapped by it: this is
// not a finding about the data. Nothing was compared at all, so it cannot be
// said whether the bytes agree -- and isVerifyMismatch must not treat it as
// a mismatch, because that would latch verify_state=failed on a replica
// nothing has looked at.
//
// Separate from a plain error too, because the CALLER has to be able to
// recognise it. A size difference means different things depending on what
// the run just did, and only the caller knows which: a run that staged a
// delta has had its base grown to the source's size by the commit, so a
// mismatch afterwards is a real fault; a run that copied nothing created no
// overlay and committed nothing, so the base is still whatever size it was
// and a mismatch is the ordinary, self-healing state after an operator
// resized the source. See cmd/vmsync, where that decision is made.
var ErrSizeMismatch = errors.New("image size mismatch")

// ErrExportUnreachable reports that an NBD export did not answer a handshake
// at the address it was dialled on.
//
// Its own sentinel because of what a caller must NOT do about it. vmsync
// exempts it from the consecutive-failure counter that drives
// -reinit-after-failures, and the reasoning is that nothing this error can
// mean is fixed by discarding the checkpoint chain and recopying: a firewall
// between the hosts, a bind address that does not cover the route, a bridge
// that is not relaying, an export that bound its port and then died. A forced
// full resync addresses none of them, so counting it would climb the counter
// until it triggered an expensive recopy that cannot help -- and a non-zero
// failure_count blocks promotion in the meantime.
//
// Deliberately not narrowed to "firewall". A dial that gets no handshake
// cannot distinguish unreachable from not-yet-serving from died-after-binding,
// and inventing that distinction from a timeout would be a guess. What the
// error says instead is what was actually observed, and lists the causes.
var ErrExportUnreachable = errors.New("nbd export unreachable")

// MismatchRange is a byte range where source and target bytes differed.
// Deliberately distinct from Extent (which carries Dirty/allocation
// semantics that don't apply here), so a caller can't accidentally conflate
// a mismatch range with a ChangedExtentsTCP dirty-bitmap range.
type MismatchRange struct {
	Offset uint64
	Length uint64
}

// mismatchScanGranularity is the sub-block size diffSubRanges scans at once a
// whole AIO chunk (up to tens of MiB) has already been found to differ
// somewhere. It operates purely on in-memory buffers already read into RAM,
// not on new NBD requests, so no protocol-level block-alignment requirement
// applies here -- unlike the request-size chosen elsewhere in this file,
// this value only trades comparison precision against CPU time and can be
// any value.
const mismatchScanGranularity = 4096

// diffSubRanges scans two equal-length buffers in mismatchScanGranularity
// chunks and returns the precise sub-ranges (relative to baseOffset) where
// they actually differ, merging adjacent differing chunks into a single
// range. Without this, compareTCP would have to report a mismatch anywhere
// inside a buffer as spanning the buffer's *entire* AIO chunk -- and
// the former -verify=online's dirty-bitmap reconciliation (since removed) discarded
// a whole MismatchRange if it overlaps a guest write anywhere in it, so an
// unrelated write next to real corruption elsewhere in the same wide chunk
// would silently hide that corruption. Called only after a whole-buffer
// bytes.Equal has already confirmed a difference exists, so the returned
// slice is never empty for well-formed equal-length inputs.
func diffSubRanges(baseOffset uint64, a, b []byte, granularity uint64) []MismatchRange {
	var out []MismatchRange
	n := uint64(len(a))
	var runStart uint64
	inRun := false
	for pos := uint64(0); pos < n; pos += granularity {
		end := pos + granularity
		if end > n {
			end = n
		}
		if !bytes.Equal(a[pos:end], b[pos:end]) {
			if !inRun {
				runStart = pos
				inRun = true
			}
		} else if inRun {
			out = append(out, MismatchRange{Offset: baseOffset + runStart, Length: pos - runStart})
			inRun = false
		}
	}
	if inRun {
		out = append(out, MismatchRange{Offset: baseOffset + runStart, Length: n - runStart})
	}
	return out
}

// CompareTCPCollect is CompareTCP, except it scans the entire image even
// past the first mismatch, returning every mismatched range instead of
// aborting on the first one. For -verify=full, where a lone mismatch is
// inconclusive on its own (the guest may have legitimately written there
// during the compare) and must be cross-referenced against a dirty bitmap
// afterward -- which needs every mismatch, not just the first. A genuine
// I/O/protocol error (never a data mismatch) still aborts immediately, same
// as CompareTCP; mismatches reflects whatever was collected before such an
// abort, mirroring CopyExtentsTCP's own "return partial progress on error"
// contract.
func CompareTCPCollect(ctx context.Context, aHost string, aPort int, aExport string, bHost string, bPort int, bExport string, ioDepth int) ([]MismatchRange, error) {
	return compareTCP(ctx, aHost, aPort, aExport, bHost, bPort, bExport, ioDepth, true)
}

// CompareChunkPlanTCP returns the chunk boundaries a digest-based verify
// should hash, which are the same ones compareTCP would have compared.
//
// Metadata only: it connects to both exports, checks their sizes agree,
// negotiates a buffer size and queries base:allocation on each side, then
// returns the resulting chunks with their digests left zero. No image data
// is read, so this costs a handful of round trips regardless of disk size.
//
// It exists as a separate step from the hashing SO THAT BOTH SIDES CAN HASH
// AT ONCE. Computing the source digests and only then asking the target for
// its own makes a verify cost source-read PLUS target-read -- serialising
// two reads that the byte comparator overlaps in one AIO pipeline. That
// trades away parallelism to save network, and on a link fast enough that
// disk is the wall it is a straight loss: the digests save the transfer and
// the serialisation gives the saving back. With the plan settled first, the
// two hashes are independent and a verify costs max(source, target).
//
// Both exports are consulted because the skip logic needs both. A range is
// skipped only when BOTH sides report it as reading zeros; skipping on the
// source alone would miss the case that matters most, a hole on the source
// against real data on the target.
//
// The returned blocks are also what gets sent to the target verbatim (see
// pkg/blockdigest): with the boundaries stated rather than recomputed on
// each side, there is no plan for the two to disagree about.
//
// Deliberately duplicates compareTCP's connect-and-plan preamble rather than
// factoring it out. The two diverge immediately afterwards, and the shared
// part is a dozen straight-line calls, against a refactor of a cgo AIO
// function whose buffer-lifetime discipline is the subtlest code here.
// PlanStats is what the zero-skip did to one disk's comparison plan.
//
// Returned rather than only logged because the caller has two uses for it the
// log line cannot serve: a verdict line that says what the pass actually cost,
// and a Prometheus series. The share that reads as zeros on both sides is a
// property of the REPLICA, not of this run -- it is the free space the guest
// has discarded back to the image -- so a run that stops reporting it hides a
// guest that has stopped trimming, which shows up as a verify getting slowly
// more expensive and nothing saying why.
type PlanStats struct {
	// TotalBytes is the export's whole size, which is the denominator.
	TotalBytes uint64
	// SkippedBytes reads as zeros on BOTH sides, so it cannot differ and is
	// not hashed. Zero when neither side reported an allocation map, which is
	// correct-but-expensive and the thing warnIfNoAllocationMap exists to say
	// out loud.
	SkippedBytes uint64
	// HashingBytes is what the plan actually covers: TotalBytes - SkippedBytes.
	HashingBytes uint64
}

// SkipPct is SkippedBytes as a percentage of TotalBytes, to two decimals.
//
// A string, formatted here, for the same reason mib_per_sec is: these go into
// log lines, and a reader comparing two runs wants "9.43" rather than
// 101261639680 against 1073741824000. Shared by both comparators so the two
// cannot drift into reporting the same ratio differently.
//
// Prometheus gets the two raw byte figures instead and divides them itself --
// a pre-divided percentage cannot be re-aggregated across disks or hosts.
func SkipPct(skipped, total uint64) string {
	if total == 0 {
		return "0.00"
	}
	return fmt.Sprintf("%.2f", (float64(skipped)/float64(total))*100.0)
}

func CompareChunkPlanTCP(ctx context.Context, aHost string, aPort int, aExport string, bHost string, bPort int, bExport string) (plan []blockdigest.Block, stats PlanStats, err error) {
	if err := ctx.Err(); err != nil {
		return nil, stats, err
	}
	a, err := nbd.Create()
	if err != nil {
		return nil, stats, fmt.Errorf("create source nbd handle: %w", err)
	}
	defer a.Close()
	b, err := nbd.Create()
	if err != nil {
		return nil, stats, fmt.Errorf("create target nbd handle: %w", err)
	}
	defer b.Close()

	// base:allocation, on BOTH handles, BEFORE connecting -- because NBD
	// settles meta contexts during the handshake. A context not asked for here
	// can never be queried afterwards, so allocationExtents below gets nothing
	// back and planCompareChunks skips nothing.
	//
	// That is exactly what this function did for a release, and it cost 32x the
	// work on a sparse disk: a 1 TB replica planned 32000 blocks -- its entire
	// virtual size -- and both sides hashed every one of them, the target at
	// 356 MiB/s, so a verify that should have taken minutes took the better
	// part of an hour and looked for all the world like a hang. compareTCP,
	// the slower byte-for-byte path, had these two lines all along; the digest
	// path, the FAST one that runs whenever the helper is deployed, did not.
	//
	// Errors discarded, in the same form compareTCP uses, because this is a
	// request and not a requirement: a server that does not grant the context
	// leaves planCompareChunks comparing everything, which is correct, just
	// expensive. What must not happen is that being INVISIBLE -- see the
	// availability check after the handshake below.
	_ = a.AddMetaContext("base:allocation")
	_ = b.AddMetaContext("base:allocation")

	if aExport != "" {
		if err := a.SetExportName(aExport); err != nil {
			return nil, stats, fmt.Errorf("set source export name %s: %w", aExport, err)
		}
	}
	if err := a.ConnectTcp(aHost, strconv.Itoa(aPort)); err != nil {
		return nil, stats, fmt.Errorf("connect source nbd tcp %s:%d: %w", aHost, aPort, err)
	}
	if bExport != "" {
		if err := b.SetExportName(bExport); err != nil {
			return nil, stats, fmt.Errorf("set target export name %s: %w", bExport, err)
		}
	}
	if err := b.ConnectTcp(bHost, strconv.Itoa(bPort)); err != nil {
		return nil, stats, fmt.Errorf("connect target nbd tcp %s:%d (export %q): %w", bHost, bPort, bExport, err)
	}

	sizeA, err := a.GetSize()
	if err != nil {
		return nil, stats, fmt.Errorf("nbd get source size: %w", err)
	}
	sizeB, err := b.GetSize()
	if err != nil {
		return nil, stats, fmt.Errorf("nbd get target size: %w", err)
	}
	if sizeA != sizeB {
		return nil, stats, fmt.Errorf("%w: source=%d target=%d", ErrSizeMismatch, sizeA, sizeB)
	}
	size := sizeA

	bufferSize := negotiateBufferSize(a, b, "source", "target")
	// Whether the server GRANTED base:allocation is only knowable after the
	// handshake, and it is the difference between hashing a disk's allocated
	// part and hashing all of it. Said out loud for that reason: the whole cost
	// of this going wrong hid for a release behind allocationExtents' Debug
	// line, which nobody runs with. Silence here means both sides answered, and
	// the "skipping ranges" line below says how much it bought.
	warnIfNoAllocationMap(a, "source")
	warnIfNoAllocationMap(b, "target")
	aZero := zeroRanges(allocationExtents(ctx, a, "source"))
	bZero := zeroRanges(allocationExtents(ctx, b, "target"))
	chunks, skippedBytes := planCompareChunks(size, bufferSize, minSkipBytes, aZero, bZero)
	stats = PlanStats{TotalBytes: size, SkippedBytes: skippedBytes, HashingBytes: size - skippedBytes}
	if skippedBytes > 0 {
		trace.Info("nbd digest: skipping ranges that read as zeros on both sides",
			"export", aExport, "skipped_bytes", skippedBytes, "total_bytes", size,
			"hashing_bytes", size-skippedBytes, "skipped_pct", SkipPct(skippedBytes, size))
	}
	plan = make([]blockdigest.Block, 0, len(chunks))
	for _, c := range chunks {
		plan = append(plan, blockdigest.Block{Offset: c.offset, Length: c.length})
	}
	return plan, stats, nil
}

// HashRangesTCP reads exactly the ranges in plan off ONE export and returns
// them with their digests filled in.
//
// One side, one connection: the caller runs two of these -- or one of these
// and one vmsync-bridge-helper pass -- concurrently, which is what makes a
// digest verify cost max(source, target) rather than their sum. Nothing here
// touches the other side, so the two cannot contend for a qemu-nbd export
// that only accepts one client at a time.
//
// The plan's digests are ignored on input; the returned slice is a fresh copy
// in the SAME ORDER, because that order is what the comparison is matched on
// and what the wire format preserves.
func HashRangesTCP(ctx context.Context, host string, port int, export string, plan []blockdigest.Block, ioDepth int) (digests []blockdigest.Block, err error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if len(plan) == 0 {
		return nil, nil
	}

	a, err := nbd.Create()
	if err != nil {
		return nil, fmt.Errorf("create nbd handle: %w", err)
	}
	defer a.Close()
	if export != "" {
		if err := a.SetExportName(export); err != nil {
			return nil, fmt.Errorf("set export name %s: %w", export, err)
		}
	}
	if err := a.ConnectTcp(host, strconv.Itoa(port)); err != nil {
		return nil, fmt.Errorf("connect nbd tcp %s:%d (export %q): %w", host, port, export, err)
	}

	// blk, not b: in this package b is conventionally the second NBD handle,
	// and this function deliberately has only one.
	chunks := make([]compareChunk, 0, len(plan))
	for _, blk := range plan {
		chunks = append(chunks, compareChunk{offset: blk.Offset, length: blk.Length})
	}
	aExport := export

	pipelineDepth := ioDepth
	if pipelineDepth < 1 {
		pipelineDepth = 1
	}

	const (
		slotFree = iota
		slotReading
	)
	type slot struct {
		state int
		buf   nbd.AioBuffer
		// idx is the slot's position in plan, carried through the pipeline
		// so a completion can write its digest straight back to that index.
		// The alternative -- append as they finish, then sort by offset --
		// would only reproduce plan order because plan happens to be sorted;
		// indexing makes the guarantee structural instead of incidental, and
		// the order IS the thing the comparison is matched on.
		idx    int
		offset uint64
		length uint64
		cookie uint64
		opErr  int
	}
	slots := make([]slot, pipelineDepth)

	digests = make([]blockdigest.Block, len(plan))
	start := time.Now()
	lastProgress := start
	nextChunk := 0
	reading := 0
	var hashedBytes uint64

	// The same per-minute line the copy pipeline emits, for the same reason,
	// and it was missing here for longer than it should have been: a verify
	// of a terabyte hashes for sixteen minutes and used to log NOTHING from
	// "hashing both sides in parallel" until it was done. An operator
	// watching that cannot tell a slow pass from a wedged one, and a run
	// that then died mid-pass left no record of how far it had got. The
	// noProgressTimeout below catches an actually-stuck connection; this is
	// what makes a merely slow one legible while it happens.
	totalBytes := blockdigest.TotalBytes(plan)
	lastLog := start
	// Moves with lastLog; see trace.ProgressRate.
	var lastBytes uint64
	// at and done come from the caller, so the completion line and the "nbd
	// digest complete" line below are one measurement rather than two taken
	// moments apart -- see CopyExtentsTCP's logProgress for what two of them
	// did to a real log.
	logProgress := func(at time.Time, done bool) {
		if !dueForProgressLog(lastLog, at, done) {
			return
		}
		percent := 100.0
		if totalBytes > 0 {
			percent = (float64(hashedBytes) / float64(totalBytes)) * 100.0
		}
		rate := trace.ProgressRate(hashedBytes, lastBytes, start, lastLog, at, done)
		trace.Info(fmt.Sprintf("nbd: digest progress (%s)  %.2f%% (%d/%d bytes) %s", export, percent, hashedBytes, totalBytes, rate))
		lastLog, lastBytes = at, hashedBytes
	}

	// Same reason compareTCP and CopyExtentsTCP carry their abort reason out
	// in a variable instead of returning from inside the loop: every exit
	// path has to reach the drain below, because libnbd requires a buffer
	// passed to AioPread to stay valid until its command is confirmed
	// complete, and other slots can still be genuinely in flight.
	var digestErr error

digestLoop:
	for nextChunk < len(chunks) || reading > 0 {
		select {
		case <-ctx.Done():
			digestErr = fmt.Errorf("nbd digest cancelled: %w", ctx.Err())
			break digestLoop
		default:
		}
		if stalled(lastProgress, time.Now(), noProgressTimeout) {
			digestErr = fmt.Errorf("nbd digest stalled: no read completed in over %s -- source connection may be half-open", noProgressTimeout)
			break digestLoop
		}

		for i := range slots {
			if slots[i].state != slotFree || nextChunk >= len(chunks) {
				continue
			}
			c := chunks[nextChunk]
			idx := i
			slots[idx].idx = nextChunk
			nextChunk++
			slots[idx].offset = c.offset
			slots[idx].length = c.length
			slots[idx].opErr = 0
			slots[idx].buf = nbd.MakeAioBuffer(uint(c.length))
			cookie, err := a.AioPread(slots[idx].buf, c.offset, &nbd.AioPreadOptargs{
				CompletionCallbackSet: true,
				CompletionCallback: func(errp *int) int {
					if errp != nil {
						slots[idx].opErr = *errp
					}
					return 0
				},
			})
			if err != nil {
				// Never issued, so libnbd never took ownership of this
				// buffer -- freeing it immediately is safe.
				slots[idx].buf.Free()
				digestErr = fmt.Errorf("source nbd aio_pread offset=%d len=%d: %w", c.offset, c.length, err)
				break digestLoop
			}
			slots[idx].cookie = cookie
			slots[idx].state = slotReading
			reading++
		}

		if reading > 0 {
			if _, err := a.Poll(10); err != nil {
				digestErr = fmt.Errorf("source nbd poll: %w", err)
				break digestLoop
			}
		}

		for i := range slots {
			if slots[i].state != slotReading {
				continue
			}
			done, err := a.AioCommandCompleted(slots[i].cookie)
			if err != nil {
				digestErr = fmt.Errorf("source nbd aio command check offset=%d: %w", slots[i].offset, err)
				break digestLoop
			}
			if !done {
				continue
			}
			lastProgress = time.Now()
			reading--
			if slots[i].opErr != 0 {
				// Confirmed complete even though it failed, so per libnbd's
				// contract the buffer is safe to free now.
				slots[i].buf.Free()
				slots[i].state = slotFree
				digestErr = fmt.Errorf("source nbd pread offset=%d len=%d: errno %d", slots[i].offset, slots[i].length, slots[i].opErr)
				break digestLoop
			}
			// Slice() aliases libnbd's own buffer, so hashing costs no copy.
			// Done here, while the read is confirmed complete and before the
			// buffer is freed -- the only window where the contents are both
			// valid and ours to look at.
			digests[slots[i].idx] = blockdigest.Block{
				Offset: slots[i].offset,
				Length: slots[i].length,
				Digest: blockdigest.Sum(slots[i].buf.Slice()),
			}
			hashedBytes += slots[i].length
			slots[i].buf.Free()
			slots[i].state = slotFree
			// Periodic only; the completion line is emitted once below, from
			// the instant "nbd digest complete" measures to.
			logProgress(time.Now(), false)
		}
	}

	// Identical drain to CopyExtentsTCP's, and for the identical reason: a
	// buffer whose command was never confirmed one way or the other must not
	// be freed, because libnbd may still write into it.
	drainDeadline := time.Now().Add(30 * time.Second)
	for {
		pending := false
		for i := range slots {
			if slots[i].state == slotFree {
				continue
			}
			done, derr := a.AioCommandCompleted(slots[i].cookie)
			if derr != nil {
				trace.Warning("nbd digest: could not confirm in-flight command completion during cleanup, freeing buffer anyway", "offset", slots[i].offset, "error", derr)
				slots[i].buf.Free()
				slots[i].state = slotFree
				continue
			}
			if done {
				// Deliberately NOT hashed. This completion is only being
				// observed here because the loop above broke out on some
				// other slot's error, so this function is about to return a
				// failure and a partial digest list would be worse than
				// none: the caller would compare it against a longer plan
				// and report a plan mismatch instead of the real error.
				slots[i].buf.Free()
				slots[i].state = slotFree
				continue
			}
			pending = true
		}
		if !pending {
			break
		}
		if time.Now().After(drainDeadline) {
			trace.Warning("nbd digest: timed out waiting for in-flight commands to settle during cleanup, abandoning remaining buffers without freeing them to avoid a use-after-free if they later complete")
			for i := range slots {
				slots[i].state = slotFree
			}
			break
		}
		a.Poll(10)
	}

	if digestErr != nil {
		return nil, digestErr
	}

	// No sort: every completion wrote to its own plan index, so digests is
	// already in plan order by construction.
	//
	// One instant for both completion lines, as in CopyExtentsTCP.
	end := time.Now()
	logProgress(end, true)

	elapsed := end.Sub(start)
	mibPerSec := 0.0
	if elapsed.Seconds() > 0 {
		mibPerSec = (float64(hashedBytes) / (1024.0 * 1024.0)) / elapsed.Seconds()
	}
	// The elapsed time here is the thing to look at when a verify is slower
	// than expected: compared against the run's total verify time it says
	// which side is the wall -- this read, or the target's own hashing pass.
	trace.Info("nbd digest complete", "export", aExport, "blocks", len(digests), "bytes", hashedBytes,
		"algo", blockdigest.DefaultAlgo, "elapsed", elapsed.Round(time.Millisecond).String(),
		"mib_per_sec", fmt.Sprintf("%.2f", mibPerSec))
	return digests, nil
}

// compareTCP is the shared implementation behind CompareTCP and
// CompareTCPCollect. With collectMismatches false, it's byte-for-byte
// CompareTCP's original behavior: the first mismatch aborts immediately and
// is the sole error. With it true, mismatches are appended to the returned
// slice and the scan continues to the end of the image.
func compareTCP(ctx context.Context, aHost string, aPort int, aExport string, bHost string, bPort int, bExport string, ioDepth int, collectMismatches bool) (mismatches []MismatchRange, err error) {
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	a, err := nbd.Create()
	if err != nil {
		return nil, fmt.Errorf("create source nbd handle: %w", err)
	}
	defer a.Close()

	b, err := nbd.Create()
	if err != nil {
		return nil, fmt.Errorf("create target nbd handle: %w", err)
	}
	defer b.Close()

	// Armed before connecting, because a meta context can only be requested
	// during the handshake. Errors are ignored on purpose: a server that
	// will not negotiate base:allocation just means allocationExtents finds
	// nothing later and the compare reads everything, which is correct and
	// is what it did before this optimisation existed.
	_ = a.AddMetaContext("base:allocation")
	_ = b.AddMetaContext("base:allocation")

	if aExport != "" {
		if err := a.SetExportName(aExport); err != nil {
			return nil, fmt.Errorf("set source export name %s: %w", aExport, err)
		}
	}
	if err := a.ConnectTcp(aHost, strconv.Itoa(aPort)); err != nil {
		return nil, fmt.Errorf("connect source nbd tcp %s:%d: %w", aHost, aPort, err)
	}
	// Named like the source side, and for a sharper reason here: a verify
	// that silently compared against the WRONG VM's disk would report a
	// mismatch on a healthy replica, or -- worse -- a match against a disk
	// that is not the one being checked.
	if bExport != "" {
		if err := b.SetExportName(bExport); err != nil {
			return nil, fmt.Errorf("set target export name %s: %w", bExport, err)
		}
	}
	if err := b.ConnectTcp(bHost, strconv.Itoa(bPort)); err != nil {
		return nil, fmt.Errorf("connect target nbd tcp %s:%d (export %q): %w", bHost, bPort, bExport, err)
	}

	sizeA, err := a.GetSize()
	if err != nil {
		return nil, fmt.Errorf("nbd get source size: %w", err)
	}
	sizeB, err := b.GetSize()
	if err != nil {
		return nil, fmt.Errorf("nbd get target size: %w", err)
	}
	if sizeA != sizeB {
		return nil, fmt.Errorf("%w: source=%d target=%d", ErrSizeMismatch, sizeA, sizeB)
	}
	size := sizeA

	bufferSize := negotiateBufferSize(a, b, "source", "target")

	// Skip what provably cannot differ. A full-image compare reads every
	// byte of BOTH sides, including the large zero regions a sparse disk is
	// mostly made of -- work the copy path never does, because it is driven
	// by an extent scan. One cheap metadata query per side buys back all of
	// it; a side that cannot answer simply contributes no skips.
	aZero := zeroRanges(allocationExtents(ctx, a, "source"))
	bZero := zeroRanges(allocationExtents(ctx, b, "target"))
	chunks, skippedBytes := planCompareChunks(size, bufferSize, minSkipBytes, aZero, bZero)
	if skippedBytes > 0 {
		trace.Info("nbd compare: skipping ranges that read as zeros on both sides",
			"export", aExport, "skipped_bytes", skippedBytes, "total_bytes", size,
			"comparing_bytes", size-skippedBytes, "skipped_pct", SkipPct(skippedBytes, size))
	}

	pipelineDepth := ioDepth
	if pipelineDepth < 1 {
		pipelineDepth = 1
	}

	const (
		sideIdle = iota
		sidePending
		sideReady
	)
	// Each side of a slot moves independently through idle -> pending ->
	// ready: idle means no buffer is live; pending means an AIO read is in
	// flight and the buffer must not be freed yet; ready means the read
	// completed successfully and the buffer holds valid data, held open
	// (not freed) until the *other* side of the same slot also reaches
	// ready, at which point the two get compared and both freed together.
	type slot struct {
		offset, length uint64

		bufA    nbd.AioBuffer
		stateA  int
		cookieA uint64
		errA    int

		bufB    nbd.AioBuffer
		stateB  int
		cookieB uint64
		errB    int
	}
	slots := make([]slot, pipelineDepth)

	nextChunk := 0
	anyOutstanding := func() bool {
		for i := range slots {
			if slots[i].stateA != sideIdle || slots[i].stateB != sideIdle {
				return true
			}
		}
		return false
	}

	start := time.Now()
	lastProgress := start
	lastLog := start
	var comparedBytes uint64
	// Moves with lastLog; see logCompareProgress below.
	var lastBytes uint64
	var compareErr error

	// A full-image compare reads every byte of both sides and can run for
	// tens of minutes. Without this it said nothing at all between the
	// "comparing source and target images" line and its verdict, so a
	// half-hour silence looked identical whether it was working, crawling,
	// or wedged -- and the run it was part of looked hung.
	//
	// Reports bytes rather than chunks: chunk count is an internal detail,
	// while bytes against the image size is the same shape the copy phase
	// reports and can be compared against it directly. Mismatches so far are
	// included when collecting, because "still going, and already 200 ranges
	// differ" is worth knowing an hour before the verdict.
	// The pair is advanced ONCE, after both branches, where the earlier shape
	// had a `lastLog = now` in each. Two assignments of something that must
	// move together is the shape where one of them eventually does not: miss it
	// in the collectMismatches branch and every later line on a
	// mismatch-collecting run silently covers two intervals.
	// at from the caller, like the other two reporters, so the completion line
	// and "nbd compare complete" are taken from one instant. That line quotes no
	// rate of its own, so nothing here disagreed with anything -- but a percent
	// and an elapsed measured a moment apart describe slightly different passes,
	// and three reporters that work the same way are one thing to understand
	// rather than three.
	logCompareProgress := func(at time.Time, done bool) {
		if !dueForProgressLog(lastLog, at, done) {
			return
		}
		percent := 100.0
		if size > 0 {
			percent = (float64(comparedBytes) / float64(size)) * 100.0
		}
		rate := trace.ProgressRate(comparedBytes, lastBytes, start, lastLog, at, done)
		if collectMismatches {
			trace.Info(fmt.Sprintf("nbd: compare progress (%s)  %.2f%% (%d/%d bytes) %s, %d mismatching range(s) so far",
				aExport, percent, comparedBytes, size, rate, len(mismatches)))
		} else {
			trace.Info(fmt.Sprintf("nbd: compare progress (%s)  %.2f%% (%d/%d bytes) %s",
				aExport, percent, comparedBytes, size, rate))
		}
		lastLog, lastBytes = at, comparedBytes
	}

compareLoop:
	for nextChunk < len(chunks) || anyOutstanding() {
		select {
		case <-ctx.Done():
			compareErr = fmt.Errorf("nbd compare cancelled: %w", ctx.Err())
			break compareLoop
		default:
		}
		if stalled(lastProgress, time.Now(), noProgressTimeout) {
			compareErr = fmt.Errorf("nbd compare stalled: no read completed in over %s -- source or target connection may be half-open", noProgressTimeout)
			break compareLoop
		}

		// Fill any fully-idle slot with the next chunk's paired reads.
		for i := range slots {
			if slots[i].stateA != sideIdle || slots[i].stateB != sideIdle || nextChunk >= len(chunks) {
				continue
			}
			c := chunks[nextChunk]
			nextChunk++
			idx := i
			slots[idx].offset = c.offset
			slots[idx].length = c.length
			slots[idx].errA = 0
			slots[idx].errB = 0

			slots[idx].bufA = nbd.MakeAioBuffer(uint(c.length))
			cookieA, err := a.AioPread(slots[idx].bufA, c.offset, &nbd.AioPreadOptargs{
				CompletionCallbackSet: true,
				CompletionCallback: func(errp *int) int {
					if errp != nil {
						slots[idx].errA = *errp
					}
					return 0
				},
			})
			if err != nil {
				// Never actually issued -- libnbd never took ownership,
				// safe to free immediately.
				slots[idx].bufA.Free()
				compareErr = fmt.Errorf("source nbd aio_pread offset=%d len=%d: %w", c.offset, c.length, err)
				break compareLoop
			}
			slots[idx].cookieA = cookieA
			slots[idx].stateA = sidePending

			slots[idx].bufB = nbd.MakeAioBuffer(uint(c.length))
			cookieB, err := b.AioPread(slots[idx].bufB, c.offset, &nbd.AioPreadOptargs{
				CompletionCallbackSet: true,
				CompletionCallback: func(errp *int) int {
					if errp != nil {
						slots[idx].errB = *errp
					}
					return 0
				},
			})
			if err != nil {
				// bufB was never handed to libnbd -- safe to free right
				// away. bufA, though, is now genuinely in flight (issued
				// just above): it must NOT be freed here, only once its own
				// completion is confirmed, below or in the drain phase.
				slots[idx].bufB.Free()
				compareErr = fmt.Errorf("target nbd aio_pread offset=%d len=%d: %w", c.offset, c.length, err)
				break compareLoop
			}
			slots[idx].cookieB = cookieB
			slots[idx].stateB = sidePending
		}

		pendingA, pendingB := false, false
		for i := range slots {
			if slots[i].stateA == sidePending {
				pendingA = true
			}
			if slots[i].stateB == sidePending {
				pendingB = true
			}
		}
		if pendingA {
			if _, err := a.Poll(10); err != nil {
				compareErr = fmt.Errorf("source nbd poll: %w", err)
				break compareLoop
			}
		}
		if pendingB {
			if _, err := b.Poll(10); err != nil {
				compareErr = fmt.Errorf("target nbd poll: %w", err)
				break compareLoop
			}
		}

		// Reads finished on the source side.
		for i := range slots {
			if slots[i].stateA != sidePending {
				continue
			}
			done, err := a.AioCommandCompleted(slots[i].cookieA)
			if err != nil {
				compareErr = fmt.Errorf("source nbd aio command check offset=%d: %w", slots[i].offset, err)
				break compareLoop
			}
			if !done {
				continue
			}
			lastProgress = time.Now()
			if slots[i].errA != 0 {
				// Confirmed complete (done == true) even though it failed,
				// so per libnbd's contract the buffer is safe to free now.
				slots[i].bufA.Free()
				slots[i].stateA = sideIdle
				compareErr = fmt.Errorf("source nbd pread offset=%d len=%d: errno %d", slots[i].offset, slots[i].length, slots[i].errA)
				break compareLoop
			}
			slots[i].stateA = sideReady
		}

		// Reads finished on the target side.
		for i := range slots {
			if slots[i].stateB != sidePending {
				continue
			}
			done, err := b.AioCommandCompleted(slots[i].cookieB)
			if err != nil {
				compareErr = fmt.Errorf("target nbd aio command check offset=%d: %w", slots[i].offset, err)
				break compareLoop
			}
			if !done {
				continue
			}
			lastProgress = time.Now()
			if slots[i].errB != 0 {
				slots[i].bufB.Free()
				slots[i].stateB = sideIdle
				compareErr = fmt.Errorf("target nbd pread offset=%d len=%d: errno %d", slots[i].offset, slots[i].length, slots[i].errB)
				break compareLoop
			}
			slots[i].stateB = sideReady
		}

		// Slots where both sides are now ready: compare and free.
		for i := range slots {
			if slots[i].stateA != sideReady || slots[i].stateB != sideReady {
				continue
			}
			bufSliceA := slots[i].bufA.Slice()
			bufSliceB := slots[i].bufB.Slice()
			match := bytes.Equal(bufSliceA, bufSliceB)
			offset, length := slots[i].offset, slots[i].length
			var subRanges []MismatchRange
			if !match {
				// Precise sub-ranges must be computed before Free() --
				// bufSliceA/bufSliceB become invalid once the underlying AIO
				// buffers are released.
				subRanges = diffSubRanges(offset, bufSliceA, bufSliceB, mismatchScanGranularity)
				if len(subRanges) == 0 {
					// Defensive: should be unreachable given match == false,
					// but silently reporting nothing for a confirmed
					// mismatch would be exactly the bug this is fixing, so
					// fall back to the whole chunk rather than drop it.
					subRanges = []MismatchRange{{Offset: offset, Length: length}}
				}
			}
			slots[i].bufA.Free()
			slots[i].bufB.Free()
			slots[i].stateA = sideIdle
			slots[i].stateB = sideIdle
			// Counted whether or not the chunk matched: this measures how
			// much of the image has been examined, not how much of it was
			// good.
			comparedBytes += length
			if !match {
				if !collectMismatches {
					first := subRanges[0]
					compareErr = fmt.Errorf("%w: mismatch at offset=%d length=%d (within chunk offset=%d length=%d)", ErrImagesDiffer, first.Offset, first.Length, offset, length)
					break compareLoop
				}
				mismatches = append(mismatches, subRanges...)
			}
			// Periodic only; the completion line is emitted once below, from
			// the instant "nbd compare complete" measures to.
			logCompareProgress(time.Now(), false)
		}
	}

	// A side already confirmed complete and held for comparison (sideReady)
	// when the loop above aborted never gets compared -- just cleaned up.
	for i := range slots {
		if slots[i].stateA == sideReady {
			slots[i].bufA.Free()
			slots[i].stateA = sideIdle
		}
		if slots[i].stateB == sideReady {
			slots[i].bufB.Free()
			slots[i].stateB = sideIdle
		}
	}

	// Wait out whatever's still genuinely in flight (sidePending) before
	// touching its buffer, same reasoning and bounded deadline as
	// CopyExtentsTCP's own drain phase: libnbd requires a buffer passed to
	// an AIO call to stay valid until AioCommandCompleted confirms it, so
	// hitting the deadline below does NOT free the remaining buffers --
	// see CopyExtentsTCP's own timeout branch for why. Never compares
	// here, and never overwrites an already-set compareErr with anything
	// found during drain -- the first real error/mismatch found above
	// always wins.
	drainDeadline := time.Now().Add(30 * time.Second)
	for {
		pending := false
		for i := range slots {
			if slots[i].stateA == sidePending {
				done, derr := a.AioCommandCompleted(slots[i].cookieA)
				switch {
				case derr != nil:
					trace.Warning("nbd: could not confirm in-flight source command completion during cleanup, freeing buffer anyway", "offset", slots[i].offset, "error", derr)
					slots[i].bufA.Free()
					slots[i].stateA = sideIdle
				case done:
					slots[i].bufA.Free()
					slots[i].stateA = sideIdle
				default:
					pending = true
				}
			}
			if slots[i].stateB == sidePending {
				done, derr := b.AioCommandCompleted(slots[i].cookieB)
				switch {
				case derr != nil:
					trace.Warning("nbd: could not confirm in-flight target command completion during cleanup, freeing buffer anyway", "offset", slots[i].offset, "error", derr)
					slots[i].bufB.Free()
					slots[i].stateB = sideIdle
				case done:
					slots[i].bufB.Free()
					slots[i].stateB = sideIdle
				default:
					pending = true
				}
			}
		}
		if !pending {
			break
		}
		if time.Now().After(drainDeadline) {
			// Do NOT free these buffers -- see CopyExtentsTCP's own
			// timeout branch for why: a command AioCommandCompleted never
			// confirmed one way or the other could still be genuinely
			// in flight on a very slow (not dead) connection, and freeing
			// its buffer now risks a native use-after-free if it later
			// completes. Abandoning them is the safe tradeoff, bounded by
			// this function returning a fatal error right after.
			trace.Warning("nbd: timed out waiting for in-flight compare commands to settle during cleanup, abandoning remaining buffers without freeing them to avoid a use-after-free if they later complete")
			for i := range slots {
				slots[i].stateA = sideIdle
				slots[i].stateB = sideIdle
			}
			break
		}
		a.Poll(10)
		b.Poll(10)
	}

	if compareErr != nil {
		return mismatches, compareErr
	}

	// "bytes" is what was actually read and compared, NOT the image size --
	// those diverge sharply on a sparse disk now that provably-zero ranges are
	// skipped, and reporting the image size here made the line read as an
	// impossible throughput (10 GiB in 14ms). image_bytes keeps the logical
	// size visible so the ratio between the two is the skip's payoff.
	//
	// One instant for both completion lines, as in CopyExtentsTCP.
	end := time.Now()
	logCompareProgress(end, true)
	trace.Info("nbd compare complete", "device", aExport, "bytes", size-skippedBytes, "image_bytes", size,
		"mismatches", len(mismatches), "elapsed", end.Sub(start).Round(time.Millisecond).String())
	return mismatches, nil
}

func WaitForTCPExport(host string, port int, exportName string, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	var lastErr error
	for {
		h, err := nbd.Create()
		if err == nil {
			// The NAME is requested, not just the port. A readiness check
			// that only asks "is something listening" answers yes to
			// ANOTHER run's export on a port this run failed to bind, and
			// the caller then writes into that run's disk. Asking for the
			// name makes the NBD handshake itself refuse.
			if exportName != "" {
				err = h.SetExportName(exportName)
			}
			if err == nil {
				err = h.ConnectTcp(host, strconv.Itoa(port))
			}
			h.Close()
			if err == nil {
				return nil
			}
		}
		lastErr = err
		if time.Now().After(deadline) {
			return fmt.Errorf("%w: nbd export %q did not answer on %s:%d within %s -- nothing there completed an NBD handshake, so either it is not serving yet or this host cannot reach it (a firewall between the two, a bind address that does not cover this route, or a bridge that is not relaying). Last error: %v",
				ErrExportUnreachable, exportName, host, port, timeout, lastErr)
		}
		time.Sleep(200 * time.Millisecond)
	}
}
