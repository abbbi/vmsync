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

package libvirtsync

import (
	"errors"
	"fmt"
	"reflect"
	"strings"
	"testing"
	"time"

	"libvirt.org/go/libvirtxml"
)

const (
	snapBase     = "/var/lib/libvirt/images/web01.qcow2"
	snapOverlay  = "/var/lib/libvirt/images/web01.snap1.qcow2"
	snapOverlay2 = "/var/lib/libvirt/images/web01.snap2.qcow2"
	snapMoved    = "/data/images/web01.qcow2"
	snapTemplate = "/var/lib/libvirt/images/template.qcow2"
	snapDataDisk = "/var/lib/libvirt/images/web01-data.qcow2"
	snapDataOver = "/var/lib/libvirt/images/web01-data.snap1.qcow2"
)

// runningDisk renders a disk the way a RUNNING domain's description does: the
// file it runs on, then its backing files nested inside one another, the last
// closed by an empty element. files[0] is the file the disk runs on.
func runningDisk(dev string, files ...string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "<disk type='file' device='disk'><driver name='qemu' type='qcow2'/><source file='%s' index='%d'/>", files[0], len(files))
	for i, f := range files[1:] {
		fmt.Fprintf(&b, "<backingStore type='file' index='%d'><format type='qcow2'/><source file='%s'/>", len(files)-1-i, f)
	}
	b.WriteString("<backingStore/>")
	b.WriteString(strings.Repeat("</backingStore>", len(files)-1))
	fmt.Fprintf(&b, "<target dev='%s' bus='virtio'/><alias name='virtio-disk0'/></disk>", dev)
	return b.String()
}

// definedDisk renders a disk the way a domain's stored definition does, which
// is also how a checkpoint keeps it: no indexes, and no empty element closing
// the chain.
func definedDisk(dev string, files ...string) string {
	var b strings.Builder
	fmt.Fprintf(&b, "<disk type='file' device='disk'><driver name='qemu' type='qcow2'/><source file='%s'/>", files[0])
	for _, f := range files[1:] {
		fmt.Fprintf(&b, "<backingStore type='file'><format type='qcow2'/><source file='%s'/>", f)
	}
	b.WriteString(strings.Repeat("</backingStore>", len(files)-1))
	fmt.Fprintf(&b, "<target dev='%s' bus='virtio'/></disk>", dev)
	return b.String()
}

func snapDomain(disks ...string) string {
	return "<domain type='kvm'><name>web01</name><memory unit='KiB'>131072</memory><devices><emulator>/usr/bin/qemu-system-x86_64</emulator>" +
		strings.Join(disks, "") + "</devices></domain>"
}

func snapCheckpoint(disks ...string) string {
	return "<domaincheckpoint><name>vmsync-cpt-2612221133-4710-000001</name><description>vmsync checkpoint</description>" +
		"<creationTime>1797939211</creationTime><disks><disk name='vda' checkpoint='bitmap' bitmap='vmsync-cpt-2612221133-4710-000001'/></disks>" +
		snapDomain(disks...) + "</domaincheckpoint>"
}

// The rule, against every state of a source that was measured on a live
// libvirt. Each case says where the disks were when vmsync last made a
// checkpoint and where they are now.
func TestSnapshotOverlays(t *testing.T) {
	const cdrom = "<disk type='file' device='cdrom'><driver name='qemu' type='raw'/><target dev='sda' bus='sata'/><readonly/></disk>"
	const network = "<disk type='network' device='disk'><driver name='qemu' type='raw'/><source protocol='rbd' name='pool/web01'/><target dev='vdc' bus='virtio'/></disk>"

	cases := []struct {
		name       string
		checkpoint string
		domain     string
		want       []SnapshotOverlay
	}{
		{
			name:       "a flat disk that has not moved is on no snapshot",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase)),
			domain:     snapDomain(runningDisk("vda", snapBase)),
		},
		{
			name:       "an overlay on top of the file the checkpoint was made on is a snapshot",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase)),
			domain:     snapDomain(runningDisk("vda", snapOverlay, snapBase)),
			want:       []SnapshotOverlay{{TargetDev: "vda", Overlay: snapOverlay, Was: snapBase}},
		},
		{
			name:       "two snapshots stacked are reported once, by the file the disk runs on",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase)),
			domain:     snapDomain(runningDisk("vda", snapOverlay2, snapOverlay, snapBase)),
			want:       []SnapshotOverlay{{TargetDev: "vda", Overlay: snapOverlay2, Was: snapBase}},
		},
		{
			name:       "a snapshot a sync already ran on top of is where its checkpoint was made, so it is not new",
			checkpoint: snapCheckpoint(definedDisk("vda", snapOverlay, snapBase)),
			domain:     snapDomain(runningDisk("vda", snapOverlay, snapBase)),
		},
		{
			name:       "that snapshot merged back leaves the disk under where it was, not over it",
			checkpoint: snapCheckpoint(definedDisk("vda", snapOverlay, snapBase)),
			domain:     snapDomain(runningDisk("vda", snapBase)),
		},
		{
			name:       "a snapshot flattened into its own overlay is the disk now, with nothing underneath",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase)),
			domain:     snapDomain(runningDisk("vda", snapOverlay)),
		},
		{
			name:       "a disk moved to another file is not on a snapshot",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase)),
			domain:     snapDomain(runningDisk("vda", snapMoved)),
		},
		{
			// The one snapshot the rule gives up, on purpose: see
			// SourceSnapshotOverlays. Reporting it would mean reporting any
			// disk on a backing file that vmsync has not seen before, linked
			// clones that were moved included.
			name:       "a snapshot taken on a disk that was moved since the checkpoint is not seen",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase)),
			domain:     snapDomain(runningDisk("vda", snapOverlay, snapMoved)),
		},
		{
			name:       "a linked clone has been on its template since it was made, and is on no snapshot",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase, snapTemplate)),
			domain:     snapDomain(runningDisk("vda", snapBase, snapTemplate)),
		},
		{
			name:       "a snapshot taken on a linked clone is one",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase, snapTemplate)),
			domain:     snapDomain(runningDisk("vda", snapOverlay, snapBase, snapTemplate)),
			want:       []SnapshotOverlay{{TargetDev: "vda", Overlay: snapOverlay, Was: snapBase}},
		},
		{
			name:       "of two disks, only the one that was snapshotted is reported",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase), definedDisk("vdb", snapDataDisk)),
			domain:     snapDomain(runningDisk("vda", snapBase), runningDisk("vdb", snapDataOver, snapDataDisk)),
			want:       []SnapshotOverlay{{TargetDev: "vdb", Overlay: snapDataOver, Was: snapDataDisk}},
		},
		{
			name:       "both disks snapshotted are both reported, in the domain's order",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase), definedDisk("vdb", snapDataDisk)),
			domain:     snapDomain(runningDisk("vda", snapOverlay, snapBase), runningDisk("vdb", snapDataOver, snapDataDisk)),
			want: []SnapshotOverlay{
				{TargetDev: "vda", Overlay: snapOverlay, Was: snapBase},
				{TargetDev: "vdb", Overlay: snapDataOver, Was: snapDataDisk},
			},
		},
		{
			name:       "a disk attached since the checkpoint has no earlier file to be over",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase)),
			domain:     snapDomain(runningDisk("vda", snapBase), runningDisk("vdb", snapDataOver, snapDataDisk)),
		},
		{
			// vda's file is under vdb now. That is a disk that changed place,
			// not a snapshot of vdb.
			name:       "a file is looked for under the disk it belonged to, not under another",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase), definedDisk("vdb", snapDataDisk)),
			domain:     snapDomain(runningDisk("vda", snapMoved), runningDisk("vdb", snapDataDisk, snapBase)),
		},
		{
			name:       "an empty cdrom and a network disk have no file and are passed over",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase), cdrom, network),
			domain:     snapDomain(runningDisk("vda", snapOverlay, snapBase), cdrom, network),
			want:       []SnapshotOverlay{{TargetDev: "vda", Overlay: snapOverlay, Was: snapBase}},
		},
		{
			name:       "a domain that is shut off still shows the chain in its stored definition",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase)),
			domain:     snapDomain(definedDisk("vda", snapOverlay, snapBase)),
			want:       []SnapshotOverlay{{TargetDev: "vda", Overlay: snapOverlay, Was: snapBase}},
		},
		{
			name:       "a domain with no devices has no disk on a snapshot",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase)),
			domain:     "<domain type='kvm'><name>web01</name></domain>",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := snapshotOverlays(tc.checkpoint, tc.domain)
			if err != nil {
				t.Fatalf("snapshotOverlays: %v", err)
			}
			if !reflect.DeepEqual(got, tc.want) {
				t.Errorf("got %+v, want %+v", got, tc.want)
			}
		})
	}
}

// The two documents as libvirt 12 printed them for a running domain with two
// snapshots stacked on a disk vmsync had synced, shortened to one disk. The
// helpers above are written after these; this is what keeps them honest.
func TestSnapshotOverlaysReadsWhatLibvirtPrints(t *testing.T) {
	const checkpoint = `<domaincheckpoint>
  <name>vmsync-cpt-2612221133-4710-000001</name>
  <description>vmsync checkpoint</description>
  <creationTime>1797939211</creationTime>
  <disks>
    <disk name='vda' checkpoint='bitmap' bitmap='vmsync-cpt-2612221133-4710-000001'/>
  </disks>
  <domain type='qemu'>
    <name>vmprobe-x1</name>
    <uuid>53f79efc-775f-40de-8c2b-185e44964035</uuid>
    <memory unit='KiB'>131072</memory>
    <currentMemory unit='KiB'>131072</currentMemory>
    <vcpu placement='static'>1</vcpu>
    <devices>
      <emulator>/usr/bin/qemu-system-x86_64</emulator>
      <disk type='file' device='disk'>
        <driver name='qemu' type='qcow2'/>
        <source file='/home/claude/disks/vmprobe-x1.qcow2'/>
        <target dev='vda' bus='virtio'/>
        <address type='pci' domain='0x0000' bus='0x01' slot='0x00' function='0x0'/>
      </disk>
    </devices>
  </domain>
</domaincheckpoint>`
	const running = `<domain type='qemu' id='251'>
  <name>vmprobe-x1</name>
  <devices>
    <emulator>/usr/bin/qemu-system-x86_64</emulator>
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2'/>
      <source file='/home/claude/disks/vmprobe-x1.b.qcow2' index='4'/>
      <backingStore type='file' index='3'>
        <format type='qcow2'/>
        <source file='/home/claude/disks/vmprobe-x1.a.qcow2'/>
        <backingStore type='file' index='1'>
          <format type='qcow2'/>
          <source file='/home/claude/disks/vmprobe-x1.qcow2'/>
          <backingStore/>
        </backingStore>
      </backingStore>
      <target dev='vda' bus='virtio'/>
      <alias name='virtio-disk0'/>
      <address type='pci' domain='0x0000' bus='0x01' slot='0x00' function='0x0'/>
    </disk>
  </devices>
</domain>`
	const shutOff = `<domain type='qemu'>
  <name>vmprobe-x1</name>
  <devices>
    <disk type='file' device='disk'>
      <driver name='qemu' type='qcow2'/>
      <source file='/home/claude/disks/vmprobe-x1.b.qcow2'/>
      <backingStore type='file'>
        <format type='qcow2'/>
        <source file='/home/claude/disks/vmprobe-x1.a.qcow2'/>
        <backingStore type='file'>
          <format type='qcow2'/>
          <source file='/home/claude/disks/vmprobe-x1.qcow2'/>
        </backingStore>
      </backingStore>
      <target dev='vda' bus='virtio'/>
    </disk>
  </devices>
</domain>`
	want := []SnapshotOverlay{{
		TargetDev: "vda",
		Overlay:   "/home/claude/disks/vmprobe-x1.b.qcow2",
		Was:       "/home/claude/disks/vmprobe-x1.qcow2",
	}}
	for name, domain := range map[string]string{"running": running, "shut off": shutOff} {
		got, err := snapshotOverlays(checkpoint, domain)
		if err != nil {
			t.Fatalf("%s: snapshotOverlays: %v", name, err)
		}
		if !reflect.DeepEqual(got, want) {
			t.Errorf("%s: got %+v, want %+v", name, got, want)
		}
	}
}

// What cannot be read is an error, never "no snapshot": the callers say that
// they could not tell, and that is a different thing to act on.
func TestSnapshotOverlaysRefusesWhatItCannotRead(t *testing.T) {
	good := snapDomain(runningDisk("vda", snapOverlay, snapBase))
	cases := []struct {
		name       string
		checkpoint string
		domain     string
		wantSaid   string
	}{
		{
			name:       "a checkpoint that keeps no domain definition",
			checkpoint: "<domaincheckpoint><name>vmsync-cpt-1</name><disks><disk name='vda' checkpoint='bitmap'/></disks></domaincheckpoint>",
			domain:     good,
			wantSaid:   "no domain definition",
		},
		{
			name:       "a checkpoint whose domain has no devices",
			checkpoint: "<domaincheckpoint><name>vmsync-cpt-1</name><domain type='kvm'><name>web01</name></domain></domaincheckpoint>",
			domain:     good,
			wantSaid:   "no domain definition",
		},
		{
			name:       "a checkpoint description that is not XML",
			checkpoint: "<domaincheckpoint><name>",
			domain:     good,
			wantSaid:   "parse the checkpoint's description",
		},
		{
			name:       "a domain definition that is not XML",
			checkpoint: snapCheckpoint(definedDisk("vda", snapBase)),
			domain:     "<domain><devices>",
			wantSaid:   "parse the domain's definition",
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got, err := snapshotOverlays(tc.checkpoint, tc.domain)
			if err == nil {
				t.Fatalf("no error, and %+v", got)
			}
			if !strings.Contains(err.Error(), tc.wantSaid) {
				t.Errorf("the error does not say %q: %v", tc.wantSaid, err)
			}
		})
	}
}

// sourceSnapshotOverlays reads libvirt three times, and which checkpoint it
// reads is the whole of its own logic: the end of vmsync's chain, which is the
// checkpoint the last sync made.
func TestSourceSnapshotOverlays(t *testing.T) {
	older := Checkpoint{Name: "vmsync-cpt-2612221133-4710-000001", Time: time.Unix(100, 0)}
	newer := Checkpoint{Name: "vmsync-cpt-2612221133-4710-000002", Parent: older.Name, Time: time.Unix(200, 0)}
	onBase := snapCheckpoint(definedDisk("vda", snapBase))
	onOverlay := snapCheckpoint(definedDisk("vda", snapOverlay, snapBase))
	domain := snapDomain(runningDisk("vda", snapOverlay, snapBase))
	failed := errors.New("libvirt said no")

	t.Run("a domain vmsync never made a checkpoint on has nothing to compare with, and is not read", func(t *testing.T) {
		got, err := sourceSnapshotOverlays(
			func() ([]Checkpoint, error) { return nil, nil },
			func(string) (string, error) { t.Error("a checkpoint was read"); return "", nil },
			func() (string, error) { t.Error("the domain was read"); return "", nil },
		)
		if err != nil || got != nil {
			t.Errorf("got %+v, %v; want nothing and no error", got, err)
		}
	})

	t.Run("it reads the checkpoint at the END of the chain", func(t *testing.T) {
		var read []string
		// The older one was made on the base and the newer one on the
		// overlay, so which is read decides the answer.
		got, err := sourceSnapshotOverlays(
			func() ([]Checkpoint, error) { return []Checkpoint{older, newer}, nil },
			func(name string) (string, error) {
				read = append(read, name)
				if name == older.Name {
					return onBase, nil
				}
				return onOverlay, nil
			},
			func() (string, error) { return domain, nil },
		)
		if err != nil {
			t.Fatalf("sourceSnapshotOverlays: %v", err)
		}
		if !reflect.DeepEqual(read, []string{newer.Name}) {
			t.Errorf("read the description of %v, want only %s", read, newer.Name)
		}
		if got != nil {
			t.Errorf("got %+v: the newest checkpoint was made on that overlay, so it is not a new snapshot", got)
		}
	})

	t.Run("it reports what the comparison finds", func(t *testing.T) {
		got, err := sourceSnapshotOverlays(
			func() ([]Checkpoint, error) { return []Checkpoint{older}, nil },
			func(string) (string, error) { return onBase, nil },
			func() (string, error) { return domain, nil },
		)
		want := []SnapshotOverlay{{TargetDev: "vda", Overlay: snapOverlay, Was: snapBase}}
		if err != nil || !reflect.DeepEqual(got, want) {
			t.Errorf("got %+v, %v; want %+v", got, err, want)
		}
	})

	t.Run("a chain that cannot be listed is an error, and nothing else is read", func(t *testing.T) {
		_, err := sourceSnapshotOverlays(
			func() ([]Checkpoint, error) { return nil, failed },
			func(string) (string, error) { t.Error("a checkpoint was read"); return "", nil },
			func() (string, error) { t.Error("the domain was read"); return "", nil },
		)
		if !errors.Is(err, failed) {
			t.Errorf("got %v, want the listing's own error", err)
		}
	})

	t.Run("a chain with two ends has no last checkpoint to read", func(t *testing.T) {
		stray := Checkpoint{Name: "vmsync-cpt-2612221133-4710-000009", Time: time.Unix(300, 0)}
		_, err := sourceSnapshotOverlays(
			func() ([]Checkpoint, error) { return []Checkpoint{older, newer, stray}, nil },
			func(string) (string, error) { t.Error("a checkpoint was read"); return "", nil },
			func() (string, error) { t.Error("the domain was read"); return "", nil },
		)
		if err == nil {
			t.Error("no error for a chain with two ends")
		}
	})

	t.Run("a checkpoint that cannot be read is an error that names it", func(t *testing.T) {
		_, err := sourceSnapshotOverlays(
			func() ([]Checkpoint, error) { return []Checkpoint{older}, nil },
			func(string) (string, error) { return "", failed },
			func() (string, error) { t.Error("the domain was read"); return "", nil },
		)
		if !errors.Is(err, failed) || !strings.Contains(err.Error(), older.Name) {
			t.Errorf("got %v, want the read's own error and the name %s", err, older.Name)
		}
	})

	t.Run("a domain that cannot be read is an error", func(t *testing.T) {
		_, err := sourceSnapshotOverlays(
			func() ([]Checkpoint, error) { return []Checkpoint{older}, nil },
			func(string) (string, error) { return onBase, nil },
			func() (string, error) { return "", failed },
		)
		if !errors.Is(err, failed) {
			t.Errorf("got %v, want the read's own error", err)
		}
	})

	t.Run("a comparison that cannot be made is an error that names the checkpoint", func(t *testing.T) {
		_, err := sourceSnapshotOverlays(
			func() ([]Checkpoint, error) { return []Checkpoint{older}, nil },
			func(string) (string, error) { return "<domaincheckpoint><name>x</name></domaincheckpoint>", nil },
			func() (string, error) { return domain, nil },
		)
		if err == nil || !strings.Contains(err.Error(), older.Name) {
			t.Errorf("got %v, want an error naming %s", err, older.Name)
		}
	})
}

func TestDiskFile(t *testing.T) {
	onFile := func(dev, file string) libvirtxml.DomainDisk {
		return libvirtxml.DomainDisk{
			Target: &libvirtxml.DomainDiskTarget{Dev: dev},
			Source: &libvirtxml.DomainDiskSource{File: &libvirtxml.DomainDiskSourceFile{File: file}},
		}
	}
	cases := []struct {
		name     string
		disk     libvirtxml.DomainDisk
		wantDev  string
		wantFile string
	}{
		{"a disk on a file", onFile("vda", snapBase), "vda", snapBase},
		{"an empty drive has a name and no file", libvirtxml.DomainDisk{Target: &libvirtxml.DomainDiskTarget{Dev: "sda"}}, "sda", ""},
		{
			"a network disk has a name and no file",
			libvirtxml.DomainDisk{
				Target: &libvirtxml.DomainDiskTarget{Dev: "vdc"},
				Source: &libvirtxml.DomainDiskSource{Network: &libvirtxml.DomainDiskSourceNetwork{Protocol: "rbd", Name: "pool/web01"}},
			},
			"vdc", "",
		},
		{
			"a disk with no target has a file and no name",
			libvirtxml.DomainDisk{Source: &libvirtxml.DomainDiskSource{File: &libvirtxml.DomainDiskSourceFile{File: snapBase}}},
			"", snapBase,
		},
		{"a disk with neither", libvirtxml.DomainDisk{}, "", ""},
	}
	for _, tc := range cases {
		if dev, file := diskFile(tc.disk); dev != tc.wantDev || file != tc.wantFile {
			t.Errorf("%s: got (%q, %q), want (%q, %q)", tc.name, dev, file, tc.wantDev, tc.wantFile)
		}
	}
}

func TestBackedBy(t *testing.T) {
	layer := func(file string, under *libvirtxml.DomainDiskBackingStore) *libvirtxml.DomainDiskBackingStore {
		return &libvirtxml.DomainDiskBackingStore{
			Source:       &libvirtxml.DomainDiskSource{File: &libvirtxml.DomainDiskSourceFile{File: file}},
			BackingStore: under,
		}
	}
	// What a running domain prints under its last file: an element with nothing in it.
	end := &libvirtxml.DomainDiskBackingStore{}
	chain := layer(snapOverlay, layer(snapBase, layer(snapTemplate, end)))

	cases := []struct {
		name  string
		chain *libvirtxml.DomainDiskBackingStore
		file  string
		want  bool
	}{
		{"the file right underneath", chain, snapOverlay, true},
		{"a file two layers down", chain, snapBase, true},
		{"the file at the bottom", chain, snapTemplate, true},
		{"a file that is not in the chain", chain, snapMoved, false},
		{"a disk with nothing underneath", nil, snapBase, false},
		{"a disk whose chain is the empty closing element", end, snapBase, false},
		{"a layer that is not a file is stepped over", &libvirtxml.DomainDiskBackingStore{
			Source:       &libvirtxml.DomainDiskSource{Network: &libvirtxml.DomainDiskSourceNetwork{Protocol: "rbd"}},
			BackingStore: layer(snapBase, nil),
		}, snapBase, true},
		// A disk the checkpoint did not know has no earlier file. A layer
		// that names no file must not answer for it.
		{"no file is in no chain, not even one with a nameless layer", layer("", layer(snapBase, nil)), "", false},
	}
	for _, tc := range cases {
		if got := backedBy(tc.chain, tc.file); got != tc.want {
			t.Errorf("%s: got %v, want %v", tc.name, got, tc.want)
		}
	}
}

func TestSnapshotOverlaysText(t *testing.T) {
	if got := SnapshotOverlaysText(nil); got != "" {
		t.Errorf("no overlay reads as %q, want nothing", got)
	}
	got := SnapshotOverlaysText([]SnapshotOverlay{
		{TargetDev: "vda", Overlay: snapOverlay, Was: snapBase},
		{TargetDev: "vdb", Overlay: snapDataOver, Was: snapDataDisk},
	})
	want := "vda runs on " + snapOverlay + ", over " + snapBase + "; vdb runs on " + snapDataOver + ", over " + snapDataDisk
	if got != want {
		t.Errorf("got  %q\nwant %q", got, want)
	}
}
