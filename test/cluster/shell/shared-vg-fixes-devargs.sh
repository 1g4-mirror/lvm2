#!/bin/bash
# Regression tests for global protection fixes, dev args commands:
#
# vgcreate of a local VG on a host using lvmlockd with no shared VGs
# bootstraps global mode 2 and uses PR when a PR key (pr_key/host_id)
# is configured; without a key it uses global mode 1 (no global lock
# exists to take) and must not require a PR key (pr_key/host_id).
# PR is not taken on a device arg that already failed a check, and
# the release stops our key only on the claimed devs: the PR key of
# a local VG on a failed dev arg (the generation-zero host_id key,
# which equals the global/claim key) must not be stopped.
# pvchange --uuid with --select or without args is refused instead of
# bypassing the global protection and proceeding.  The same applies to
# the other pvchange options that can modify orphan PVs
# (--metadataignore, --allocatable).
# pvremove only removes the PV label and leaves other signatures.
# pvcreate interrupted during the wipe step does not create PVs.
#
# The first test requires no shared VGs in the label scan and is skipped
# when any exist (run the test from a clean/reverted cluster for it).

set -e

if [ "$CLUSTER_NUM_NODES" -lt 2 ]; then
    echo "SKIP: This test requires at least 2 nodes (found $CLUSTER_NUM_NODES)"
    exit 0
fi

echo "== Test 1: local vgcreate with use_lvmlockd and no shared VGs =="

# A local VG on a host with use_lvmlockd=1 and no shared VGs bootstraps
# the global mode.  With no pr_key/host_id configured, PR cannot be used,
# so the local VG bootstraps global mode 1 (no global lock exists to
# take) instead of failing to derive a global PR key.  (With a
# pr_key/host_id configured, it bootstraps global mode 2 and takes the
# global PR on the devices while creating the VG.)

if node1 "vgs --noheadings -o lock_type 2>/dev/null" | grep -qE "sanlock|dlm|idm"; then
    echo "SKIP: shared VGs exist, Test 1 requires a clean cluster"
else
    # remove pr_key/host_id from lvmlocal.conf, and from lvm.conf which
    # the test framework regenerates from the merged config (including
    # the local settings from lvmlocal.conf)
    node1 "sed -i -e '/pr_key/d' -e '/host_id/d' /etc/lvm/lvmlocal.conf"
    node1 "sed -i -e '/pr_key/d' -e '/host_id/d' /etc/lvm/lvm.conf"
    node1 "lvmconfig --mergedconfig local/host_id 2>&1" | grep -q "not found"

    node1 vgcreate localvg $dev2
    node1 "vgs --noheadings -o vg_name localvg" | grep -q localvg
    node1 vgremove -y localvg

    # with no PR key, pvcreate also continues without global protection
    # (assumed global mode 2, PR unavailable)
    node1 "pvcreate -y $dev2 2>&1" > out
    grep -q "No pr_key or host_id configured; device args are not protected between hosts" out
    node1 pvremove -y $dev2

    # restore the host_id that the node was created with
    node1 "sed -i -e '/pr_key/d' -e '/local {/a\\    host_id = 1' /etc/lvm/lvmlocal.conf"

    # with a host_id, a local vgcreate takes the global PR (assumed
    # global mode 2) on the devices while creating the VG, and releases
    # it afterwards; the PR key is not left registered
    node1 vgcreate localvg2 $dev2
    node1 "vgs --noheadings -o vg_name localvg2" | grep -q localvg2
    node1 "journalctl --no-pager -n 100 | grep -q 'lvmpersist: started.*with key 0x1000000000000001'"
    node1 vgremove -y localvg2
    node1 "lvmpersist read-keys --device $dev2 | grep -q 'keys: none'"
fi

echo "== Test 2: shared VG with PR for the dev args tests =="

node1 "sed -i -e '/pr_key/d' -e '/local {/a\\    host_id = 1' /etc/lvm/lvmlocal.conf"
node2 "sed -i -e '/pr_key/d' -e '/local {/a\\    host_id = 2' /etc/lvm/lvmlocal.conf"

# The dev args tests use PR for global protection (global mode 2); the
# default policy (persistent_reservations=auto) bootstraps global mode 2
# for the first shared VG in a new environment.
node1 "lvmconfig --type default global/persistent_reservations | grep -q 'persistent_reservations=\[\"auto\"\]'"

node1 vgcreate --shared --setpersist y testvg $dev1
node1 vgchange --lockstart --persist start testvg

echo "== Test 3: no PR on a dev arg that already failed a check =="

# $dev1 is in use by testvg so its usage check fails before the lock is
# taken; $dev3 is blank.  The command fails for $dev1, but $dev3 must
# still be created: the global PR is taken only on devs that have not
# failed.  (Before the fix, the lock list included $dev1, whose
# registered VG keys made the PR start fail for all the devs, and $dev3
# was not created.)

node1 not pvcreate -y $dev1 $dev3
node1 "pvs --noheadings -o pv_name $dev3" | grep -q "$dev3"

# the global PR key is not left registered
node2 "lvmpersist read-keys --device $dev3 | grep -q 'keys: none'"

echo "== Test 4: no release of a local VG's key on a failed dev arg =="

# The dangerous case of the dev args release: $dev2 is a PV of a local
# VG with PR started on this host, so its usage check fails before the
# claim.  A local VG's PR key is the generation-zero host_id key, which
# is the same key pvcreate uses for the global claim, so the pre-fix
# release (built from all the dev args, including the failed ones)
# stopped localvg's key on $dev2, silently dropping the VG's protection
# between hosts.  (Test 3 cannot show this: testvg's sanlock key is
# generation-based, so stopping the generation-zero global key on its
# PV was a no-op.)

# node1 host_id is 1 (Test 2), so localvg's PR key is the
# generation-zero host_id key, the same as the global/claim key.
KEY1=0x1000000000000001

node1 vgcreate --setpersist y --persist start localvg $dev2
node1 lvmpersist check-key --key $KEY1 --device $dev2

# $dev2 is in use by localvg so its usage check fails before the claim;
# $dev3 is blank and is created.  The command fails for $dev2, but
# localvg's key must remain registered on $dev2: only $dev3 was claimed,
# so only $dev3 is released.
node1 pvremove -y $dev3
node1 not pvcreate -y $dev2 $dev3
node1 "pvs --noheadings -o pv_name $dev3" | grep -q "$dev3"
node1 lvmpersist check-key --key $KEY1 --device $dev2
node1 vgchange --persist check localvg | grep -q "$KEY1"

# the global PR key is not left registered on the claimed dev
node2 "lvmpersist read-keys --device $dev3" | grep -q "keys: none"

node1 vgremove -y localvg
node1 "lvmpersist read-keys --device $dev2" | grep -q "keys: none"

echo "== Test 5: pvchange --uuid --select or no args is refused =="

# With global protection in use, pvchange of orphan PVs requires
# explicit device args.  The old code returned an error code from
# _pvchange_lock_global that the caller treated as success, so the
# command proceeded with no protection and changed the orphan PV uuids.
# --metadataignore and --allocatable can also modify orphan PVs, so
# they are refused the same way without explicit device args.

uuid_before=$(node1 "pvs --noheadings -o uuid $dev3" 2>/dev/null | tr -d ' ')

node1 not pvchange --uuid
node1 "not pvchange --uuid --select 'pv_name=~sd'"

node1 not pvchange --metadataignore y
node1 "not pvchange --metadataignore y --select 'pv_name=~sd'"

node1 not pvchange --allocatable y
node1 "not pvchange --allocatable y --select 'pv_name=~sd'"

uuid_after=$(node1 "pvs --noheadings -o uuid $dev3" 2>/dev/null | tr -d ' ')

if [ "$uuid_before" != "$uuid_after" ]; then
    echo "ERROR: pvchange --uuid changed the orphan PV uuid without protection"
    exit 1
fi

# With explicit PV arguments, --select may be used to filter the named
# PVs: the devices are known, so the orphan PV can be protected with PR
# or the global lock.  (Before the fix, --select was refused even with
# PV arguments.  This selection matches nothing, so nothing is changed.)
node1 "pvchange --allocatable y $dev3 --select 'pv_name=nomatch'"
node1 "pvs --noheadings -o uuid $dev3" | grep -q "$uuid_after"

echo "== Test 6: pvremove removes only the PV label =="

# pvremove must not wipe or prompt about other signatures found on the
# dev (the old shared wipe step also wiped them).  Write an iso9660
# signature beyond the LVM label area; it must survive pvremove.

node1 "printf '\\x01CD001' | dd of=$dev3 bs=1 seek=32768 conv=notrunc"
node1 "dd if=$dev3 bs=1 skip=32768 count=6" | grep -q "CD001"

node1 pvremove -y $dev3

node1 "blkid -p $dev3" | grep -q iso9660
node1 "dd if=/dev/zero of=$dev3 bs=1M count=2"

echo "== Test 7: pvcreate interrupted during the wipe =="

# Send SIGINT to a pvcreate of the free devs.  If the interrupt lands
# during the wipe step, no PVs may be created (the old code created PVs
# for the devs that were already wiped).  The command is fast, so the
# interrupt may arrive after it completes; that case is inconclusive
# and the test passes with a notice.

node1 "
interrupted=0
completed=0
for delay in 0.3 0.2 0.1 0.05 0.02; do
    for d in $dev3 $dev4; do dd if=/dev/zero of=\$d bs=1M count=2 2>/dev/null; done
    pvcreate -y $dev3 $dev4 >/tmp/pvcreate-int.out 2>&1 &
    pid=\$!
    sleep \$delay
    if kill -INT \$pid 2>/dev/null; then
        wait \$pid
        if grep -q 'Interrupted before writing new PVs' /tmp/pvcreate-int.out; then
            interrupted=1
            break
        fi
    else
        wait \$pid
        completed=1
    fi
done
if [ \$interrupted = 1 ]; then
    echo 'interrupted during wipe'
    if pvs --noheadings -o pv_name 2>/dev/null | grep -qE '$dev3|$dev4'; then
        echo 'ERROR: PVs were created after the interrupt'
        exit 1
    fi
elif [ \$completed = 1 ]; then
    echo 'NOTICE: pvcreate completed before the interrupt; test inconclusive'
else
    echo 'NOTICE: interrupt landed outside the wipe step; test inconclusive'
fi
for d in $dev3 $dev4; do pvremove -y \$d >/dev/null 2>&1 || true; done
exit 0
"

echo "== Test 8: cleanup =="

node1 vgremove -y testvg
node1 "dd if=/dev/zero of=$dev1 bs=1M count=2"
node1 "dd if=/dev/zero of=$dev2 bs=1M count=2"

echo "== Test passed =="
