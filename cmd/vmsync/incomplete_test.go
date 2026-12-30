package main

import (
	"strings"
	"testing"

	"vmsync/pkg/failover"
)

// A sync must never go on into a replica whose own metadata says a full copy
// into it did not end, and the refusal has to say which copy that was.
//
// Why it is a refusal and not a warning: a full sync writes no
// pending_checkpoint, so a full copy that armed the record, made the first
// checkpoint of a new chain and died mid-copy leaves a source with a parent
// to build on and a target whose bases are half-written. A delta applied to
// those is consistent with no point in time, and the run then succeeds and
// clears the record, taking the evidence with it.
//
// Why the words matter: the same replica is refused by other checks too, each
// with a reason of its own, and this one is the reason that is true. So what
// it says is tested here, part by part.
func TestASyncIsRefusedIntoAReplicaWhoseFullCopyDidNotEnd(t *testing.T) {
	// 1798556216 is 2026-12-29T14:56:56Z.
	const rebuilt = "verb=reinit,at=1798556216,action=df9a91fba50dac8b,host=hv-a,aside=1798556216"

	// What every refusal says, whatever the record holds: which replica, the
	// promotion's own words for the record, what follows from it, and the way
	// out both by hand and by the count.
	always := []string{
		"refusing to sync into web01: ",
		"a full copy of this replica was STARTED and never recorded as finished",
		"no sync can go on from it",
		"Rebuild the replica with -reinit;",
		"-reinit-after-failures does that on its own once its count is reached",
	}

	for _, tc := range []struct {
		name   string
		record string
		refuse bool
		// say is what this refusal has to hold besides `always`, never is what
		// it must not.
		say   []string
		never []string
	}{
		{name: "no record: the ordinary case"},
		{name: "blanks only, which is how an emptied field reads", record: "   \n"},
		{
			name: "a rebuild that set the disks aside", record: rebuilt, refuse: true,
			say:   []string{"(reinit, begun 2026-12-29T14:56:56Z from hv-a, action df9a91fba50dac8b)", "Anything that copy displaced is beside the disks, named with the suffix .vmsync-replaced-1798556216, and nothing removes it while this record is set"},
			never: []string{"could not be read"},
		},
		{
			name: "a rebuild that deleted what it replaced: no stamp, so no files are named", record: "verb=reinit,at=1798556216,action=df9a91fba50dac8b,host=hv-a", refuse: true,
			say:   []string{"(reinit, begun 2026-12-29T14:56:56Z from hv-a, action df9a91fba50dac8b)"},
			never: []string{"vmsync-replaced", "displaced"},
		},
		{
			name: "a first full copy, which has no action id here", record: "verb=full-sync,at=1798556216,host=hv-a", refuse: true,
			say:   []string{"(full-sync, begun 2026-12-29T14:56:56Z from hv-a)"},
			never: []string{", action", "vmsync-replaced"},
		},
		{
			name: "a restore", record: "verb=restore,at=1798556216,action=ab12,host=hv-b,aside=1798556300", refuse: true,
			say: []string{"(restore, begun 2026-12-29T14:56:56Z from hv-b, action ab12)", "the suffix .vmsync-replaced-1798556300,"},
		},
		{
			name: "neither a host nor an action recorded", record: "verb=reinit,at=1798556216", refuse: true,
			say:   []string{"(reinit, begun 2026-12-29T14:56:56Z)"},
			never: []string{"Z from", ", action"},
		},
		{
			// Presence is the finding, so a value this build cannot parse still
			// refuses -- the same policy pkg/failover and the displaced-set
			// sweep apply to this field.
			name: "a value this build cannot read is quoted as it stands", record: "something-from-a-later-version", refuse: true,
			say:   []string{`, and the record it left could not be read (replica_incomplete="something-from-a-later-version")`},
			never: []string{"begun", "vmsync-replaced"},
		},
		{
			name: "one it cannot read that still carries a stamp names the files all the same", record: "at=never,aside=1798556216", refuse: true,
			say:   []string{`could not be read (replica_incomplete="at=never,aside=1798556216")`, "the suffix .vmsync-replaced-1798556216,"},
			never: []string{"begun"},
		},
		{
			name: "blanks around a record are not part of it", record: "  " + rebuilt + "\n", refuse: true,
			say:   []string{"(reinit, begun 2026-12-29T14:56:56Z from hv-a, action df9a91fba50dac8b)", "the suffix .vmsync-replaced-1798556216,"},
			never: []string{"could not be read", "\n"},
		},
	} {
		t.Run(tc.name, func(t *testing.T) {
			err := incompleteReplicaRefusal("web01", tc.record)
			if !tc.refuse {
				if err != nil {
					t.Fatalf("a healthy replica was refused: %v", err)
				}
				return
			}
			if err == nil {
				t.Fatal("a sync was let into a replica whose full copy did not end: a delta lands on a half-written image, and the run then reports success and clears the record")
			}
			msg := err.Error()
			for _, want := range append(append([]string{}, always...), tc.say...) {
				if !strings.Contains(msg, want) {
					t.Errorf("the refusal does not say %q, and an operator has to read which replica, which copy, and what to do:\n%s", want, msg)
				}
			}
			for _, not := range tc.never {
				if strings.Contains(msg, not) {
					t.Errorf("the refusal says %q, which this record gives no ground for:\n%s", not, msg)
				}
			}
		})
	}
}

// The refusal of a sync and the refusal of a promotion speak of the same
// record, and the runbook has one entry for it. That entry is found by the
// words both open with, and by the copy both name, so the two are held
// together here: reword one, and this says the other has to follow.
func TestTheSyncAndThePromotionNameAnUnfinishedCopyInTheSameWords(t *testing.T) {
	const record = "verb=reinit,at=1798556216,action=df9a91fba50dac8b,host=hv-a,aside=1798556216"
	const shared = "a full copy of this replica was STARTED and never recorded as finished (reinit, begun 2026-12-29T14:56:56Z from hv-a, action df9a91fba50dac8b)"

	_, promote := failover.AssessPromote(failover.TargetState{Role: failover.RoleTarget, ReplicaIncomplete: record}, failover.PromoteOptions{})
	if promote == nil {
		t.Fatal("a promotion of a replica whose full copy did not end was not refused, so there is nothing to compare the sync's words with")
	}
	sync := incompleteReplicaRefusal("web01", record)
	if sync == nil {
		t.Fatal("a sync into a replica whose full copy did not end was not refused")
	}
	for who, msg := range map[string]string{"the promotion": promote.Error(), "the sync": sync.Error()} {
		if !strings.Contains(msg, shared) {
			t.Errorf("%s does not say %q, so the two refusals of one record read as two different findings:\n%s", who, shared, msg)
		}
	}
	// Both name the same files, by the suffix the rebuild gave them.
	for who, msg := range map[string]string{"the promotion": promote.Error(), "the sync": sync.Error()} {
		if !strings.Contains(msg, replacedDiskSuffix+"1798556216") {
			t.Errorf("%s does not name the files with the suffix %s1798556216:\n%s", who, replacedDiskSuffix, msg)
		}
	}
}
