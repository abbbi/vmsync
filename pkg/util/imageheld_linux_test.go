//go:build linux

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

package util

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"
	"syscall"
	"testing"
	"time"
)

// RemoteImageHeldForWriting, RUN rather than read. util_test.go covers what
// its three answers mean; these cover what produces them, which is a shell
// and qemu on some host and so cannot be judged from the command's text.

// shRunner runs a command the way the remote host would, in a local shell.
// path, when set, goes in front of PATH so that a stub can stand in for a
// program.
type shRunner struct {
	path string
}

func (r shRunner) Run(ctx context.Context, cmd string) (string, error) {
	c := exec.CommandContext(ctx, "sh", "-c", cmd)
	if r.path != "" {
		c.Env = append(os.Environ(), "PATH="+r.path+":"+os.Getenv("PATH"))
	}
	out, err := c.CombinedOutput()
	return string(out), err
}

// stubQemuImg puts a qemu-img made of body on a directory it returns for PATH.
func stubQemuImg(t *testing.T, body string) string {
	t.Helper()
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "qemu-img"), []byte("#!/bin/sh\n"+body+"\n"), 0o755); err != nil {
		t.Fatalf("write the qemu-img stub: %v", err)
	}
	return dir
}

// The decision is made on qemu-img's two exit codes and on nothing it prints.
// The stubs print what a real qemu-img says in the opposite case, in English
// and in French, so an implementation that read the text would get every one
// of these wrong.
func TestTheImageCheckGoesByExitCodesAlone(t *testing.T) {
	for _, tc := range []struct {
		name     string
		stub     string
		wantHeld bool
	}{
		{
			name:     "opens only when asked to ignore the lock: a writer has it",
			stub:     `case " $* " in *" -U "*) echo "image: x"; exit 0 ;; esac; echo "image: x  file format: qcow2"; exit 1`,
			wantHeld: true,
		},
		{
			name: "opens without being asked to ignore the lock: nobody writes it",
			stub: `echo "Failed to get shared \"write\" lock"; echo "Impossible d'obtenir le verrou"; exit 0`,
		},
		{
			name: "opens neither way: missing or unreadable, which is not a writer",
			stub: `echo "image: x  file format: qcow2"; exit 1`,
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			held, err := RemoteImageHeldForWriting(context.Background(), shRunner{path: stubQemuImg(t, tc.stub)}, "/data/it's here/web 01.qcow2")
			if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if held != tc.wantHeld {
				t.Errorf("held = %t, want %t", held, tc.wantHeld)
			}
		})
	}
}

// The property the stand-down of a sync rests on, on real qemu: an image that
// a qemu process has open for writing is reported held for as long as that
// process has it, and not before or after. `qemu-img commit` holds its base
// the same way. qemu-nbd is the writer here because `--fork` returns once the
// image is open and held, and not before.
//
// The check is asked once the writer holds the image, and once it is gone,
// never while it opens it. That is not a convenience of the test: the check's
// first look takes qemu's lock for a moment, as any reader does, and a writer
// that opens the image in that moment is refused. A sync asks under the run
// lock of the target, where nothing else can be opening the replica's disks.
func TestAnImageAQemuProcessWritesIsReportedHeld(t *testing.T) {
	for _, tool := range []string{"qemu-img", "qemu-nbd"} {
		if _, err := exec.LookPath(tool); err != nil {
			t.Skip(tool + " not available")
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	defer cancel()
	dir := t.TempDir()
	image := filepath.Join(dir, "base.qcow2")
	if out, err := exec.Command("qemu-img", "create", "-f", "qcow2", image, "16M").CombinedOutput(); err != nil {
		t.Fatalf("create %s: %v: %s", image, err, out)
	}
	held := func(path string) bool {
		t.Helper()
		h, err := RemoteImageHeldForWriting(ctx, shRunner{}, path)
		if err != nil {
			t.Fatalf("the check failed: %v", err)
		}
		return h
	}

	if held(image) {
		t.Fatal("an image nobody has open is reported held")
	}

	pidFile := filepath.Join(dir, "writer.pid")
	if out, err := exec.CommandContext(ctx, "qemu-nbd", "--fork", "-f", "qcow2", "-k", filepath.Join(dir, "writer.sock"), "--pid-file", pidFile, image).CombinedOutput(); err != nil {
		t.Fatalf("start qemu-nbd on %s: %v: %s", image, err, out)
	}
	raw, err := os.ReadFile(pidFile)
	if err != nil {
		t.Fatalf("qemu-nbd left no pid file: %v", err)
	}
	pid, err := strconv.Atoi(strings.TrimSpace(string(raw)))
	if err != nil || pid <= 1 {
		t.Fatalf("qemu-nbd's pid file holds %q", raw)
	}
	writer, _ := os.FindProcess(pid)
	gone := func() bool { return writer.Signal(syscall.Signal(0)) != nil }
	// Whatever the assertions below make of it, the writer does not outlive
	// the test.
	t.Cleanup(func() {
		if !gone() {
			writer.Kill()
		}
	})

	if !held(image) {
		t.Error("an image a qemu process has open for writing is not reported held: a sync would start beside a commit that is still running")
	}

	if err := writer.Signal(syscall.SIGTERM); err != nil {
		t.Fatalf("end qemu-nbd: %v", err)
	}
	for deadline := time.Now().Add(20 * time.Second); !gone(); time.Sleep(20 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("qemu-nbd did not end when asked")
		}
	}
	if held(image) {
		t.Error("an image is still reported held after its writer has ended: every later sync would stand down")
	}

	if held(filepath.Join(dir, "absent.qcow2")) {
		t.Error("an image that does not exist is reported held")
	}
}
