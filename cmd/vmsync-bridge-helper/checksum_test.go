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
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	"vmsync/pkg/blockdigest"
	"vmsync/pkg/nbdclient"
	"vmsync/pkg/nbdclient/nbdclienttest"
)

func diskPattern(n int) []byte {
	b := make([]byte, n)
	for i := range b {
		b[i] = byte(i*13 + i/97)
	}
	return b
}

func startExport(t *testing.T, data []byte, export string) *nbdclienttest.Server {
	t.Helper()
	s, err := nbdclienttest.NewServer(data, export)
	if err != nil {
		t.Fatalf("start fake export: %v", err)
	}
	t.Cleanup(s.Close)
	return s
}

func checksumCfg(s *nbdclienttest.Server, export string) checksumConfig {
	return checksumConfig{
		NBDAddr: s.Addr(),
		Export:  export,
		Timeout: 5 * time.Second,
	}
}

// request builds what vmsync sends: a header declaring the longest range in
// the body, then the ranges verbatim.
func request(t *testing.T, declaredMax uint64, ranges ...blockdigest.Range) *bytes.Buffer {
	t.Helper()
	var buf bytes.Buffer
	if err := blockdigest.WriteRequest(&buf, blockdigest.DefaultHeader(declaredMax), ranges); err != nil {
		t.Fatalf("WriteRequest: %v", err)
	}
	return &buf
}

// expected computes the digests vmsync's side would hold: the very same
// ranges, hashed over the source bytes. Verbatim, matching what the helper
// must do -- no planning on either side.
func expected(ranges []blockdigest.Range, source []byte) []blockdigest.Block {
	var blocks []blockdigest.Block
	for _, r := range ranges {
		if r.Length == 0 {
			continue
		}
		blocks = append(blocks, blockdigest.Block{
			Offset: r.Offset,
			Length: r.Length,
			Digest: blockdigest.Sum(source[r.Offset : r.Offset+r.Length]),
		})
	}
	return blocks
}

// chunked mimics the copy's own chunking: one span broken into chunk-sized
// ranges. This is the shape vmsync actually sends -- CopyExtentsTCP caps
// each chunk at the negotiated buffer size and hashes them individually --
// so tests that want a realistic request build it this way rather than
// asking for one enormous range.
func chunked(offset, length, chunk uint64) []blockdigest.Range {
	var out []blockdigest.Range
	for length > 0 {
		n := chunk
		if length < n {
			n = length
		}
		out = append(out, blockdigest.Range{Offset: offset, Length: n})
		offset += n
		length -= n
	}
	return out
}

// readResponse parses the helper's output and checks its header, the way
// vmsync will.
func readResponse(t *testing.T, out *bytes.Buffer, declaredMax uint64) []blockdigest.Block {
	t.Helper()
	h, blocks, err := blockdigest.ReadResponse(out)
	if err != nil {
		t.Fatalf("ReadResponse: %v", err)
	}
	if err := h.Check(blockdigest.DefaultHeader(declaredMax)); err != nil {
		t.Fatalf("response header Check: %v", err)
	}
	return blocks
}

// The property that matters: the digests the helper prints must equal the
// digests computed independently over the same plan and the same bytes. If
// they do, vmsync's side (which hashes during the copy) will agree with it.
func TestRunChecksumDigestsMatchTheSourceOfTruth(t *testing.T) {
	const bs = 4096
	data := diskPattern(32 * bs)
	s := startExport(t, data, "vm-vda")

	written := append(chunked(0, 8*bs, bs), chunked(20*bs, 3*bs, bs)...)

	var out bytes.Buffer
	if err := runChecksum(context.Background(), checksumCfg(s, "vm-vda"), request(t, bs, written...), &out); err != nil {
		t.Fatalf("runChecksum: %v", err)
	}
	got := readResponse(t, &out, bs)
	want := expected(written, data)

	if len(got) != len(want) {
		t.Fatalf("got %d digests, want %d", len(got), len(want))
	}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("block %d = %+v, want %+v", i, got[i], want[i])
		}
	}

	m, err := blockdigest.Compare(want, got)
	if err != nil {
		t.Fatalf("Compare: %v", err)
	}
	if len(m) != 0 {
		t.Errorf("Compare found %d mismatches on identical data", len(m))
	}
}

// The end this whole feature exists for: a target whose bytes differ from
// what the copy sent must be reported, and localised to the right block.
func TestRunChecksumSurfacesTargetSideCorruption(t *testing.T) {
	const bs = 4096
	source := diskPattern(16 * bs)

	target := make([]byte, len(source))
	copy(target, source)
	target[6*bs+11] ^= 0x80 // one flipped bit in block 6

	s := startExport(t, target, "vm-vda")
	written := chunked(0, uint64(len(source)), bs)

	var out bytes.Buffer
	if err := runChecksum(context.Background(), checksumCfg(s, "vm-vda"), request(t, bs, written...), &out); err != nil {
		t.Fatalf("runChecksum: %v", err)
	}

	m, err := blockdigest.Compare(expected(written, source), readResponse(t, &out, bs))
	if err != nil {
		t.Fatalf("Compare: %v", err)
	}
	if len(m) != 1 {
		t.Fatalf("got %d mismatches, want exactly 1: %v", len(m), m)
	}
	if m[0].Offset != 6*bs {
		t.Errorf("mismatch reported at %d, want %d", m[0].Offset, 6*bs)
	}
}

// Unwritten regions must not be hashed. A target whose UNWRITTEN bytes
// differ from the source is not this run's problem -- reporting it would
// turn the pre-commit check from "did this run land" into "is the whole
// disk correct", which is what a periodic -verify is for.
func TestRunChecksumIgnoresBytesOutsideTheWrittenRanges(t *testing.T) {
	const bs = 4096
	source := diskPattern(16 * bs)

	target := make([]byte, len(source))
	copy(target, source)
	for i := 8 * bs; i < 16*bs; i++ {
		target[i] ^= 0xff // wholly different, but never written by this run
	}

	s := startExport(t, target, "e")
	written := chunked(0, 8*bs, bs)

	var out bytes.Buffer
	if err := runChecksum(context.Background(), checksumCfg(s, "e"), request(t, bs, written...), &out); err != nil {
		t.Fatalf("runChecksum: %v", err)
	}
	m, err := blockdigest.Compare(expected(written, source), readResponse(t, &out, bs))
	if err != nil {
		t.Fatalf("Compare: %v", err)
	}
	if len(m) != 0 {
		t.Errorf("mismatches reported for bytes this run never wrote: %v", m)
	}
}

// A sync that wrote nothing must not dial: the check should be a no-op
// rather than depending on the export existing. It must still emit a
// well-formed header, so the far side's version check runs.
func TestRunChecksumEmptyPlanNeitherDialsNorReportsBlocks(t *testing.T) {
	s := startExport(t, diskPattern(4096), "e")

	cfg := checksumCfg(s, "e")
	// A deliberately unreachable address: if the empty plan dialled, this
	// would fail, which is the assertion.
	cfg.NBDAddr = "127.0.0.1:1"

	var out bytes.Buffer
	if err := runChecksum(context.Background(), cfg, request(t, 4096), &out); err != nil {
		t.Fatalf("runChecksum with an empty plan: %v", err)
	}
	if got := readResponse(t, &out, 4096); len(got) != 0 {
		t.Errorf("empty plan reported %d blocks", len(got))
	}
	if n := s.Reads(); n != 0 {
		t.Errorf("empty plan issued %d reads", n)
	}
}

// Zero-length ranges plan no blocks, same as no ranges at all.
func TestRunChecksumZeroLengthRangesPlanNothing(t *testing.T) {
	s := startExport(t, diskPattern(4096), "e")
	var out bytes.Buffer
	in := request(t, 4096, blockdigest.Range{Offset: 0, Length: 0}, blockdigest.Range{Offset: 2048, Length: 0})
	if err := runChecksum(context.Background(), checksumCfg(s, "e"), in, &out); err != nil {
		t.Fatalf("runChecksum: %v", err)
	}
	if got := readResponse(t, &out, 4096); len(got) != 0 {
		t.Errorf("reported %d blocks for zero-length ranges", len(got))
	}
	if n := s.Reads(); n != 0 {
		t.Errorf("issued %d reads for zero-length ranges", n)
	}
}

// Asking for an export the server does not have must fail loudly, and with
// the typed error, because it is the signature of connecting to a stale
// qemu-nbd from an earlier run rather than to this disk.
func TestRunChecksumWrongExportIsRefused(t *testing.T) {
	s := startExport(t, diskPattern(4096), "right-name")
	var out bytes.Buffer
	err := runChecksum(context.Background(), checksumCfg(s, "wrong-name"),
		request(t, 4096, blockdigest.Range{Offset: 0, Length: 4096}), &out)
	if err == nil {
		t.Fatal("runChecksum against the wrong export succeeded")
	}
	if !errors.Is(err, nbdclient.ErrExportNotFound) {
		t.Errorf("err = %v, want ErrExportNotFound", err)
	}
	if out.Len() != 0 {
		t.Errorf("stdout got %q on failure; it must carry a response only", out.String())
	}
}

// stdout carries a response and nothing else, so a failure mid-pass must
// leave it empty rather than truncated -- a truncated but well-formed
// response would reach vmsync as a plan mismatch and hide the real error.
func TestRunChecksumWritesNothingOnFailure(t *testing.T) {
	const bs = 4096
	// The export is smaller than the plan, so a later read fails after
	// earlier ones have already succeeded.
	s := startExport(t, diskPattern(2*bs), "e")
	var out bytes.Buffer
	// Chunked, so the first two ranges read fine and a later one runs off
	// the end -- a genuine mid-pass failure, not a request refused up front.
	err := runChecksum(context.Background(), checksumCfg(s, "e"),
		request(t, bs, chunked(0, 8*bs, bs)...), &out)
	if err == nil {
		t.Fatal("reading past the end of the export succeeded")
	}
	if out.Len() != 0 {
		t.Errorf("stdout got %q after a mid-pass failure, want nothing", out.String())
	}
}

func TestRunChecksumRejectsMalformedRequest(t *testing.T) {
	s := startExport(t, diskPattern(4096), "e")
	const hdr = "vmsync-digest 1 xxh64 4096\n"
	for _, tc := range []struct{ name, in string }{
		{"no header", "0 512\n"},
		{"three body fields", hdr + "0 512 7\n"},
		{"one body field", hdr + "512\n"},
		{"non-numeric", hdr + "start 512\n"},
		{"shell diagnostic", hdr + "0 512\nsh: no such file\n"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var out bytes.Buffer
			if err := runChecksum(context.Background(), checksumCfg(s, "e"), strings.NewReader(tc.in), &out); err == nil {
				t.Errorf("runChecksum(%q) succeeded, want an error", tc.in)
			}
		})
	}
}

// Version skew must be refused before any work, and as ErrFormatMismatch --
// hashing with the wrong algorithm would produce digests differing
// everywhere, arriving as "this replica is corrupt".
func TestRunChecksumRefusesUnsupportedRequestHeader(t *testing.T) {
	s := startExport(t, diskPattern(64<<10), "e")
	for _, tc := range []struct{ name, header string }{
		{"newer format version", "vmsync-digest 99 xxh64 4096"},
		{"unknown algorithm", "vmsync-digest 1 blake3 4096"},
		{"the algorithm we moved away from", "vmsync-digest 1 crc32c 4096"},
		{"zero block size", "vmsync-digest 1 xxh64 0"},
		{"absurd block size", fmt.Sprintf("vmsync-digest 1 xxh64 %d", uint64(blockdigest.MaxBlockSize)+1)},
	} {
		t.Run(tc.name, func(t *testing.T) {
			var out bytes.Buffer
			err := runChecksum(context.Background(), checksumCfg(s, "e"),
				strings.NewReader(tc.header+"\n0 4096\n"), &out)
			if !errors.Is(err, blockdigest.ErrFormatMismatch) {
				t.Errorf("err = %v, want ErrFormatMismatch", err)
			}
			if out.Len() != 0 {
				t.Errorf("stdout got %q for a refused request", out.String())
			}
			if n := s.Reads(); n != 0 {
				t.Errorf("a refused request still issued %d reads", n)
			}
		})
	}
}

// The defining property of the exchange: the helper hashes exactly the
// ranges it was given, one digest per requested range, with no coalescing,
// splitting or reordering.
//
// This is what lets vmsync hash the copy's own chunks -- whose boundaries
// follow extent starts and match no grid -- rather than re-chunking the copy
// onto one. If the helper canonicalised instead, it would hash different
// bytes than the copy did and every run would report a mismatch.
func TestRunChecksumHashesRequestedRangesVerbatim(t *testing.T) {
	const bs = 4096
	data := diskPattern(16 * bs)
	s := startExport(t, data, "e")

	// Deliberately awkward: unaligned, out of order, adjacent-but-separate,
	// and of differing lengths -- everything a canonicalising planner would
	// "tidy up", and none of which it may.
	written := []blockdigest.Range{
		{Offset: 3 * bs, Length: bs},   // out of order relative to the next
		{Offset: 17, Length: 100},      // unaligned, tiny
		{Offset: bs, Length: bs},       // adjacent to the next, must NOT merge
		{Offset: 2 * bs, Length: bs},   //   "
		{Offset: 9*bs + 7, Length: bs}, // unaligned, straddles a grid line
	}

	var out bytes.Buffer
	if err := runChecksum(context.Background(), checksumCfg(s, "e"), request(t, bs, written...), &out); err != nil {
		t.Fatalf("runChecksum: %v", err)
	}
	got := readResponse(t, &out, bs)

	if len(got) != len(written) {
		t.Fatalf("got %d blocks for %d requested ranges -- the helper re-planned them: %v", len(got), len(written), got)
	}
	for i, r := range written {
		if got[i].Offset != r.Offset || got[i].Length != r.Length {
			t.Errorf("block %d = %d+%d, want the requested %d+%d (order and boundaries must be preserved)",
				i, got[i].Offset, got[i].Length, r.Offset, r.Length)
		}
	}
	m, err := blockdigest.Compare(expected(written, data), got)
	if err != nil {
		t.Fatalf("Compare: %v", err)
	}
	if len(m) != 0 {
		t.Errorf("digests disagree on identical data: %v", m)
	}
}

// A range longer than the header's declared maximum means the two sides
// disagree about the format, so it is refused rather than split -- the
// responder sized its buffer on that promise.
func TestRunChecksumRefusesRangeLongerThanDeclaredMax(t *testing.T) {
	s := startExport(t, diskPattern(64<<10), "e")
	var out bytes.Buffer
	err := runChecksum(context.Background(), checksumCfg(s, "e"),
		// Declares 4096, then asks for 8192.
		strings.NewReader("vmsync-digest 1 xxh64 4096\n0 8192\n"), &out)
	if !errors.Is(err, blockdigest.ErrFormatMismatch) {
		t.Errorf("err = %v, want ErrFormatMismatch", err)
	}
	if out.Len() != 0 {
		t.Errorf("stdout got %q for a refused request", out.String())
	}
}

// The response must echo the request's header, so vmsync's Check confirms
// the helper obeyed rather than assuming it.
func TestRunChecksumEchoesTheRequestHeader(t *testing.T) {
	const bs = 8192
	s := startExport(t, diskPattern(32<<10), "e")
	var out bytes.Buffer
	if err := runChecksum(context.Background(), checksumCfg(s, "e"),
		request(t, bs, chunked(0, 32<<10, bs)...), &out); err != nil {
		t.Fatalf("runChecksum: %v", err)
	}
	h, _, err := blockdigest.ReadResponse(&out)
	if err != nil {
		t.Fatalf("ReadResponse: %v", err)
	}
	if want := blockdigest.DefaultHeader(bs); h != want {
		t.Errorf("response header = %+v, want %+v", h, want)
	}
}

func TestRunChecksumRespectsCancelledContext(t *testing.T) {
	s := startExport(t, diskPattern(64<<10), "e")
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	var out bytes.Buffer
	err := runChecksum(ctx, checksumCfg(s, "e"),
		request(t, 4096, chunked(0, 64<<10, 4096)...), &out)
	if !errors.Is(err, context.Canceled) {
		t.Errorf("err = %v, want context.Canceled", err)
	}
}

// Whatever shape the ranges arrive in, the digests must agree with what
// vmsync computed over the same ranges. Different shapes legitimately give
// different BLOCKS now -- the helper hashes verbatim -- but each shape must
// still be self-consistent between the two sides, which is the only property
// the comparison depends on.
func TestRunChecksumAgreesWithVmsyncForEveryRequestShape(t *testing.T) {
	const bs = 4096
	data := diskPattern(16 * bs)
	s := startExport(t, data, "e")

	shapes := [][]blockdigest.Range{
		{{Offset: 0, Length: 8 * bs}},
		{{Offset: 4 * bs, Length: 4 * bs}, {Offset: 0, Length: 4 * bs}},
		{{Offset: 0, Length: bs}, {Offset: bs, Length: bs}, {Offset: 2 * bs, Length: bs}},
		{{Offset: 11, Length: 7}, {Offset: 5*bs + 1, Length: bs - 2}},
	}
	for i, shape := range shapes {
		var out bytes.Buffer
		if err := runChecksum(context.Background(), checksumCfg(s, "e"), request(t, 8*bs, shape...), &out); err != nil {
			t.Fatalf("shape %d: runChecksum: %v", i, err)
		}
		m, err := blockdigest.Compare(expected(shape, data), readResponse(t, &out, 8*bs))
		if err != nil {
			t.Fatalf("shape %d: Compare: %v", i, err)
		}
		if len(m) != 0 {
			t.Errorf("shape %d: digests disagree on identical data: %v", i, m)
		}
	}
}

// TestRunChecksumReportsProgressSeparatelyFromTheResponse pins the two
// properties the progress writer has to have, because getting either wrong is
// worse than having no progress at all.
//
// First, it must not touch out. stdout carries the digest response, and
// vmsync parses it strictly: one progress line mixed in would turn a verify
// that found nothing wrong into a format error, which is reported as a
// BROKEN CHECK rather than a clean pass.
//
// Second, the final line must be emitted even for a plan that finishes inside
// one interval. The interval is a minute and most plans are far shorter than
// that, so without the done-forces-one rule the overwhelmingly common case
// would report nothing and the field would look broken.
func TestRunChecksumReportsProgressSeparatelyFromTheResponse(t *testing.T) {
	const bs = 4096
	data := diskPattern(32 * bs)
	s := startExport(t, data, "vm-vda")
	written := chunked(0, 8*bs, bs)

	cfg := checksumCfg(s, "vm-vda")
	var progress bytes.Buffer
	cfg.Progress = &progress

	var out bytes.Buffer
	if err := runChecksum(context.Background(), cfg, request(t, bs, written...), &out); err != nil {
		t.Fatalf("runChecksum: %v", err)
	}

	// The response still parses, and still says what it said without progress.
	got := readResponse(t, &out, bs)
	want := expected(written, data)
	if len(got) != len(want) {
		t.Fatalf("got %d digests, want %d -- progress leaked into the response", len(got), len(want))
	}

	line := progress.String()
	if line == "" {
		t.Fatal("no progress line for a completed pass; a pass shorter than one interval must still report its completion")
	}
	if !strings.Contains(line, "100.00%") {
		t.Errorf("progress does not report completion: %q", line)
	}
	if !strings.Contains(line, "vm-vda") {
		t.Errorf("progress does not name the export, so two disks' lines cannot be told apart: %q", line)
	}
	if strings.Contains(line, "checksum:") {
		t.Errorf("progress carries its own prefix; vmsync adds one, and two read as a stutter: %q", line)
	}
	// THE COMPLETION LINE IS AN AVERAGE, and says so, through the real path
	// rather than through formatDigestLine alone. Every other line quotes the
	// rate over its own interval; this is the one an operator keeps, and the
	// label is all that tells the two apart. A pass this short emits only this
	// line, which is exactly why the assertion fits here.
	if !strings.Contains(line, "MiB/s average") {
		t.Errorf("the completion line does not report a labelled average: %q", line)
	}
}

// TestRunChecksumWithoutProgressWriterIsSilent keeps the writer optional: the
// pre-commit check and every test above pass no writer, and a nil one must not
// panic.
func TestRunChecksumWithoutProgressWriterIsSilent(t *testing.T) {
	const bs = 4096
	data := diskPattern(8 * bs)
	s := startExport(t, data, "vm-vda")

	cfg := checksumCfg(s, "vm-vda")
	if cfg.Progress != nil {
		t.Fatal("checksumCfg should leave Progress nil, so the default is silence")
	}
	var out bytes.Buffer
	if err := runChecksum(context.Background(), cfg, request(t, bs, chunked(0, 4*bs, bs)...), &out); err != nil {
		t.Fatalf("runChecksum with no progress writer: %v", err)
	}
	if len(readResponse(t, &out, bs)) != 4 {
		t.Error("the response changed when progress was disabled")
	}
}

// safeProgress is an io.Writer a test can read while the beat is still
// writing to it. bytes.Buffer is not one: the beat runs on its own goroutine
// for the whole pass, so every assertion made DURING a pass -- which is the
// only time a liveness line exists to assert on -- would be a data race.
type safeProgress struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (w *safeProgress) Write(p []byte) (int, error) {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.buf.Write(p)
}

func (w *safeProgress) String() string {
	w.mu.Lock()
	defer w.mu.Unlock()
	return w.buf.String()
}

// TestRunChecksumReportsLivenessWhileBlockedOnARead is the whole point of the
// beat, end to end: a helper stuck inside one read still says so.
//
// Before it, a line was only produced when a BLOCK completed, so a helper
// wedged mid-read was indistinguishable from a helper doing honest work on a
// large block -- and the side waiting had to allow for the slowest legitimate
// block, which is tens of minutes. This test holds a read open and asserts
// that the pass keeps speaking anyway, which is what lets vmsync bound the
// wait on silence alone.
//
// MUTATION CAUGHT: emitting only when bytes have moved (the old behaviour)
// produces no line at all here, because no block completes while the read is
// held.
func TestRunChecksumReportsLivenessWhileBlockedOnARead(t *testing.T) {
	const bs = 4096
	data := diskPattern(32 * bs)
	s := startExport(t, data, "vm-vda")

	release := make(chan struct{})
	var once sync.Once
	releaseOnce := func() { once.Do(func() { close(release) }) }
	defer releaseOnce()
	blocked := make(chan struct{})
	var blockedOnce sync.Once
	s.SetBeforeRead(func(off, length uint64) {
		blockedOnce.Do(func() { close(blocked) })
		<-release
	})

	cfg := checksumCfg(s, "vm-vda")
	var progress safeProgress
	cfg.Progress = &progress
	cfg.Interval = 5 * time.Millisecond

	done := make(chan error, 1)
	go func() {
		var out bytes.Buffer
		done <- runChecksum(context.Background(), cfg, request(t, bs, chunked(0, 8*bs, bs)...), &out)
	}()

	<-blocked
	deadline := time.After(10 * time.Second)
	for !strings.Contains(progress.String(), "digest alive (vm-vda)") {
		select {
		case err := <-done:
			t.Fatalf("the pass finished (%v) without ever reporting liveness; a helper held inside a read must still speak: %q", err, progress.String())
		case <-deadline:
			t.Fatalf("no liveness line while a read was held open: %q", progress.String())
		case <-time.After(5 * time.Millisecond):
		}
	}

	if line := progress.String(); !strings.Contains(line, "still reading the block at 0+") {
		t.Errorf("liveness line does not name the block being read: %q", line)
	}
	// Both ages, through the real path: the block's own, which is what the
	// sentence measures, and the pass's beside it. snapshot stamps the first
	// under the same lock as the offset, so the age cannot belong to a block
	// the line does not name.
	if line := progress.String(); !strings.Contains(line, "(pass ") {
		t.Errorf("liveness line reports only one age, so the block's and the pass's cannot be told apart: %q", line)
	}

	releaseOnce()
	if err := <-done; err != nil {
		t.Fatalf("runChecksum: %v", err)
	}
	if line := progress.String(); !strings.Contains(line, "100.00%") {
		t.Errorf("a pass that finished did not report completion: %q", line)
	}
}

// TestSnapshotAgesTheBlockItNames pins the half of the liveness line that no
// formatting test can reach: that the age belongs to the block in flight and
// restarts with each one.
//
// The distinguishing case is the second reading(): a pass that has been running
// a while and has just handed the reader a new block must report a fresh age,
// not an accumulating one. Handing the line the age of the PASS instead is what
// it used to do, and what made every new block on an old pass read as a stall.
func TestSnapshotAgesTheBlockItNames(t *testing.T) {
	var p digestProgress

	// Before any read there is no block, so there is nothing to age. Length is
	// what reports that, because the planner drops zero-length ranges and one
	// therefore never reaches the reader.
	if s := p.snapshot(); s.Length != 0 || s.BlockAge != 0 {
		t.Errorf("a pass that has read nothing reports Length=%d BlockAge=%s; want 0 and 0, "+
			"or the line ages a block nobody is reading", s.Length, s.BlockAge)
	}

	p.reading(4096, 8192)
	time.Sleep(30 * time.Millisecond)
	first := p.snapshot()
	if first.Offset != 4096 || first.Length != 8192 {
		t.Fatalf("snapshot lost the block: offset=%d length=%d", first.Offset, first.Length)
	}
	if first.BlockAge <= 0 {
		t.Errorf("a block outstanding for 30ms reports BlockAge=%s; a liveness line cannot say "+
			"how long a read has been stuck if the age never advances", first.BlockAge)
	}

	// The next block starts its own clock. Asserted as "younger than the one
	// before" rather than against a threshold, so a loaded machine cannot fail
	// it: 30ms separates them and the new age is microseconds.
	p.reading(16384, 4096)
	second := p.snapshot()
	if second.BlockAge >= first.BlockAge {
		t.Errorf("a new block reports BlockAge=%s, not younger than the previous block's %s: "+
			"the age is accumulating across blocks, which is the pass's age wearing the block's name",
			second.BlockAge, first.BlockAge)
	}
	if second.Offset != 16384 {
		t.Errorf("snapshot named block %d after reading(16384, 4096)", second.Offset)
	}
}

// TestDigestBeatSaysProgressOnlyWhenBytesMoved pins the emit rule itself,
// away from any export: progress when the count advanced, liveness when it
// did not, and exactly one line per tick either way.
//
// MUTATIONS CAUGHT: inverting the comparison, which makes every line of a
// healthy pass a liveness line and so stops reporting throughput at all --
// the number the two sides of a verify are read against each other by; and
// emitting both forms on one tick, which doubles the log budget the cadence
// was chosen to fit.
func TestDigestBeatSaysProgressOnlyWhenBytesMoved(t *testing.T) {
	hashed := uint64(0)
	snapshot := func() digestState {
		return digestState{HashedBytes: hashed, TotalBytes: 100, Offset: 4096, Length: 4096}
	}
	tick := make(chan time.Time)
	stop := make(chan struct{})
	var got []digestState
	emitted := make(chan struct{})
	go digestBeat(stop, tick, snapshot, func(s digestState) {
		got = append(got, s)
		emitted <- struct{}{}
	})

	beat := func(to uint64) {
		t.Helper()
		hashed = to
		tick <- time.Now()
		select {
		case <-emitted:
		case <-time.After(5 * time.Second):
			t.Fatal("the beat did not emit for a tick")
		}
	}
	beat(10) // the first line always has something to say
	beat(20) // advanced
	beat(20) // stalled: nothing completed this tick
	beat(50) // advanced again
	close(stop)

	want := []bool{true, true, false, true}
	if len(got) != len(want) {
		t.Fatalf("got %d lines for %d ticks, want one each: %+v", len(got), len(want), got)
	}
	for i, w := range want {
		if got[i].Moved != w {
			t.Errorf("line %d: Moved = %v, want %v (%+v)", i, got[i].Moved, w, got[i])
		}
	}
}

// TestDigestBeatPrefersAStopOverAPendingTick covers the race that only shows
// up under load: a pass whose last block completes just as a tick fires.
//
// select picks uniformly at random when both are ready, so without the second
// check the beat emits "still reading the block at X" for a block it has
// already finished, in the log of a pass that succeeded, immediately before
// the 100% line. Looped, because a race that happens half the time passes a
// single run half the time.
func TestDigestBeatPrefersAStopOverAPendingTick(t *testing.T) {
	for i := 0; i < 200; i++ {
		tick := make(chan time.Time, 1)
		stop := make(chan struct{})
		tick <- time.Now()
		close(stop)
		emitted := 0
		digestBeat(stop, tick, func() digestState { return digestState{} }, func(digestState) { emitted++ })
		if emitted != 0 {
			t.Fatalf("round %d: the beat emitted after it was stopped", i)
		}
	}
}

// TestFormatDigestLineKeepsTheProgressFormVerbatim guards the half of the
// output that is not new. Operators grep "digest progress", vmsync carries
// the line into its own log unchanged, and the bench greps it too: the
// liveness line had to be a new shape BESIDE it, never a reshaping of it.
func TestFormatDigestLineKeepsTheProgressFormVerbatim(t *testing.T) {
	moved := formatDigestLine("vm-vdb", digestState{HashedBytes: 50, TotalBytes: 100, Offset: 1, Length: 2, Moved: true}, time.Second, "12.50 MiB/s")
	if !strings.HasPrefix(moved, "digest progress (vm-vdb)  50.00% (50/100 bytes) ") {
		t.Errorf("progress line changed shape: %q", moved)
	}
	if strings.Contains(moved, "still reading") {
		t.Errorf("progress line leaked the liveness wording: %q", moved)
	}
	// The rate is the caller's, rendered by trace.ProgressRate, and reaches the
	// line as given. Recomputing one here from HashedBytes and the pass age is
	// exactly what this helper used to do, and is the average this change
	// replaced with the interval.
	if !strings.HasSuffix(moved, " 12.50 MiB/s\n") {
		t.Errorf("progress line does not end with the rate it was handed: %q", moved)
	}

	// The completion line is the caller's doing too: it passes done to
	// trace.ProgressRate, which labels the average. This function must carry
	// that through rather than having an opinion about it.
	final := formatDigestLine("vm-vdb", digestState{HashedBytes: 100, TotalBytes: 100, Moved: true}, time.Minute, "1.67 MiB/s average")
	if !strings.HasSuffix(final, " 1.67 MiB/s average\n") {
		t.Errorf("completion line lost the average label: %q", final)
	}

	// The two durations are deliberately different, and that is the assertion:
	// 12s is how long THIS block has been outstanding, 1m30s how long the pass
	// has run. Handed the pass age for both -- which is what this line used to
	// print -- every fresh block on an hour-old pass reads as an hour-long
	// stall. Swapped, the line fails here rather than merely looking odd.
	still := formatDigestLine("vm-vdb", digestState{
		HashedBytes: 50, TotalBytes: 100, Offset: 4096, Length: 8192,
		BlockAge: 12 * time.Second,
	}, 90*time.Second, "99.00 MiB/s")
	if !strings.Contains(still, "digest alive (vm-vdb)") {
		t.Errorf("liveness line is not recognisable as one: %q", still)
	}
	if !strings.Contains(still, "still reading the block at 4096+8192 after 12s (pass 1m30s)") {
		t.Errorf("liveness line does not age the block it names, with the pass age beside it: %q", still)
	}

	// A pass stuck before its first read names no block and ages none: a zero
	// Length is what says so, because the planner drops zero-length ranges so
	// one never reaches the reader. "the block at 0+0 after 0s" would be a
	// worse answer than saying nothing has started.
	nothing := formatDigestLine("vm-vdb", digestState{TotalBytes: 100}, 30*time.Second, "0.00 MiB/s")
	if !strings.Contains(nothing, "no block read started yet after 30s") {
		t.Errorf("a pass stuck before its first read does not say so: %q", nothing)
	}
	if strings.Contains(nothing, "the block at 0+0") {
		t.Errorf("a pass with no block in flight named one anyway: %q", nothing)
	}
	// No MiB/s on a liveness line: the rate since the start of the pass is
	// not the rate now, and printing one beside "nothing moved this tick"
	// invites exactly the wrong reading. Asserted against a line that was
	// HANDED a rate, so it pins the discard rather than an absent input.
	if strings.Contains(still, "MiB/s") {
		t.Errorf("liveness line quotes a throughput it cannot know: %q", still)
	}
	if strings.Contains(still, "99.00") {
		t.Errorf("liveness line printed the rate it was handed: %q", still)
	}
}

// TestChecksumIntervalDefaultsToTheSharedCadence keeps the test-only knob
// from becoming a deployment one. vmsync's stall bound is a multiple of
// trace.ProgressInterval and assumes the helper beats on it; a default that
// drifted from it would silently change what that bound means.
func TestChecksumIntervalDefaultsToTheSharedCadence(t *testing.T) {
	const bs = 4096
	data := diskPattern(8 * bs)
	s := startExport(t, data, "vm-vda")
	cfg := checksumCfg(s, "vm-vda")
	if cfg.Interval != 0 {
		t.Fatalf("checksumCfg sets Interval = %v; production must leave it zero so the default applies", cfg.Interval)
	}

	src, err := os.ReadFile("checksum.go")
	if err != nil {
		t.Fatalf("read checksum.go: %v", err)
	}
	if !strings.Contains(string(src), "interval = trace.ProgressInterval") {
		t.Error("runChecksum no longer falls back to trace.ProgressInterval, so the helper's cadence and vmsync's stall bound can drift apart")
	}
}
