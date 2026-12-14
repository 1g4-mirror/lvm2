#!/bin/bash
#
# shared-vg-lockstart-errors.sh - Test lockstart error reporting
#
# Verifies that vgchange --lockstart produces descriptive error
# messages for common failure scenarios, and that the EEXIST
# (already started) case is handled silently.  Test 6 also verifies
# that a lockstart using a duplicate host_id fails without affecting
# the node that owns the host_id.
#
# Tests cover:
# - Already started lockspace produces no error (Test 1)
# - Sanlock not running: EMANAGER Phase 1 error (Test 2)
# - wdmd not running: SANLK_WD_ERROR Phase 2 error (Test 3)
# - Invalid host_id: EHOSTID Phase 1 error (Test 4)
# - Host_id conflict: SANLK_HOSTID_BUSY Phase 2 error (Test 5)
# - Host_id conflict with an LV active exclusive: lockstart fails
#   with SANLK_HOSTID_BUSY and the existing owner is unaffected (Test 6)
#

set -e

LOCKD_SERVICE="lvmlockd"


# ---------------------------------------------------------------
# Test 1: lockstart on already-started lockspace — no error
#
# vgcreate --shared auto-starts the lockspace.  A second
# vgchange --lockstart should silently succeed with no output
# (no "Starting locking..." and no "start failed" messages).
# This verifies the EEXIST fix in lockd_start_vg().
# ---------------------------------------------------------------

echo "== Test 1: already started - no error output =="

node1 vgcreate --shared testvg $dev1 $dev2

noden 1 "vgchange --lockstart testvg 2>&1" > out || true
cat out
if grep -q 'start failed' out; then
    echo "ERROR: unexpected 'start failed' message for already-started VG"
    exit 1
fi
if grep -q 'Starting locking' out; then
    echo "ERROR: unexpected 'Starting locking' message for already-started VG"
    exit 1
fi

cleanup_vg testvg

echo "== Test 1 passed =="


# ---------------------------------------------------------------
# Test 2: EMANAGER — sanlock not running
#
# With sanlock stopped, lm_prepare_lockspace_sanlock() cannot
# connect (sanlock_register fails) and returns -EMANAGER.
# lockd_start_vg() logs "lock manager sanlock is not running".
# This is a Phase 1 (synchronous) error.
# ---------------------------------------------------------------

echo "== Test 2: sanlock not running (EMANAGER) =="

node1 vgcreate --shared testvg $dev1 $dev2
node1 vgchange --lockstop testvg
sleep 1

noden 1 systemctl stop sanlock

noden 1 "vgchange --lockstart testvg 2>&1" > out || true
cat out
if ! grep -q 'lock manager.*not running' out; then
    echo "ERROR: expected 'lock manager not running' error"
    exit 1
fi
echo "EMANAGER error message verified"

noden 1 systemctl start sanlock
noden 1 systemctl restart $LOCKD_SERVICE
sleep 2

node1 vgchange --lockstart testvg
cleanup_vg testvg

echo "== Test 2 passed =="


# ---------------------------------------------------------------
# Test 3: SANLK_WD_ERROR — wdmd not running
#
# With wdmd killed, a standard (non-nowatchdog) lockstart should
# fail because sanlock cannot connect to the watchdog daemon.
# lockd_get_start_result() logs "watchdog connection or
# activation error".  This is a Phase 2 (async) error.
#
# Environment-dependent: if the test VM has direct /dev/watchdog
# access, sanlock may succeed without wdmd.  Skip if so.
# ---------------------------------------------------------------

echo "== Test 3: wdmd not running (SANLK_WD_ERROR) =="

node1 vgcreate --shared testvg $dev1 $dev2
node1 vgchange --lockstop testvg
sleep 1

noden 1 killall -9 wdmd
for i in $(seq 1 10); do
    noden 1 pgrep -x wdmd > /dev/null 2>&1 || break
    sleep 1
done

rc=0
noden 1 "vgchange --lockstart testvg 2>&1" > out || rc=$?
cat out

if [ "$rc" -ne 0 ]; then
    if ! grep -q 'start failed.*watchdog' out; then
        echo "ERROR: expected 'watchdog' error message"
        exit 1
    fi
    echo "SANLK_WD_ERROR message verified"
else
    if grep -q 'start failed.*watchdog' out; then
        echo "SANLK_WD_ERROR message verified (command exited 0 despite error)"
    else
        echo "SKIP: sanlock has direct watchdog access, wdmd not required"
    fi
    node1 vgchange --lockstop testvg || true
fi

# Restore wdmd and services
noden 1 killall -9 sanlock lvmlockd 2>/dev/null || true
sleep 1
noden 1 systemctl reset-failed sanlock || true
noden 1 systemctl reset-failed $LOCKD_SERVICE || true
noden 1 systemctl reset-failed wdmd || true
noden 1 dmsetup remove testvg-lvmlock 2>/dev/null || true
noden 1 rm -f /dev/shm/wdmd
noden 1 systemctl start wdmd
noden 1 systemctl start sanlock
noden 1 systemctl start $LOCKD_SERVICE
sleep 2

node1 vgchange --lockstart testvg
cleanup_vg testvg

echo "== Test 3 passed =="


# ---------------------------------------------------------------
# Test 4: EHOSTID — invalid sanlock host_id
#
# Set host_id to an invalid value (0) in lvmlocal.conf, then
# lockstart.  lm_prepare_lockspace_sanlock() rejects invalid
# host_id and returns -EHOSTID.  lockd_start_vg() logs
# "invalid sanlock host_id".  This is a Phase 1 (synchronous)
# error.
# ---------------------------------------------------------------

echo "== Test 4: invalid host_id (EHOSTID) =="

node1 vgcreate --shared testvg $dev1 $dev2
node1 vgchange --lockstop testvg
sleep 1

# Save the original host_id and set an invalid one
noden 1 "cp /etc/lvm/lvmlocal.conf /etc/lvm/lvmlocal.conf.bak"
noden 1 "sed -i 's/host_id = .*/host_id = 0/' /etc/lvm/lvmlocal.conf"

noden 1 "vgchange --lockstart testvg 2>&1" > out || true
cat out
if ! grep -q 'invalid.*host_id' out; then
    echo "ERROR: expected 'invalid host_id' error"
    exit 1
fi
echo "EHOSTID error message verified"

# Restore original host_id and restart lvmlockd to clear stale
# lockspace state from the failed EHOSTID attempt
noden 1 "cp /etc/lvm/lvmlocal.conf.bak /etc/lvm/lvmlocal.conf"
noden 1 systemctl restart $LOCKD_SERVICE
sleep 2

node1 vgchange --lockstart testvg
cleanup_vg testvg

echo "== Test 4 passed =="


# ---------------------------------------------------------------
# Test 5: SANLK_HOSTID_BUSY — host_id conflict
#
# With node1 holding the lockspace using host_id 1, set node2's
# host_id to 1 and try lockstart on node2.  sanlock detects
# another host owns the delta lease for that host_id slot and
# sanlock_add_lockspace_timeout() returns -262.
# lockd_get_start_result() logs "host_id is being used by
# another host".  This is a Phase 2 (async) error.
# ---------------------------------------------------------------

echo "== Test 5: host_id conflict (SANLK_HOSTID_BUSY) =="

node1 vgcreate --shared testvg $dev1 $dev2

# Set node2's host_id to 1 (same as node1) and restart lvmlockd
noden 2 "cp /etc/lvm/lvmlocal.conf /etc/lvm/lvmlocal.conf.bak"
noden 2 "sed -i 's/host_id = .*/host_id = 1/' /etc/lvm/lvmlocal.conf"
noden 2 systemctl restart $LOCKD_SERVICE
sleep 2

rc=0
noden 2 "vgchange --lockstart testvg 2>&1" > out || rc=$?
cat out
if [ "$rc" -eq 0 ]; then
    echo "ERROR: expected lockstart to fail with host_id conflict"
    exit 1
fi
if ! grep -q 'host_id.*being used' out; then
    echo "ERROR: expected 'host_id is being used by another host' error"
    exit 1
fi
echo "SANLK_HOSTID_BUSY error message verified"

# Restore node2's host_id and restart lvmlockd
noden 2 "cp /etc/lvm/lvmlocal.conf.bak /etc/lvm/lvmlocal.conf"
noden 2 systemctl restart $LOCKD_SERVICE
sleep 2

node2 vgchange --lockstart testvg
cleanup_vg testvg

echo "== Test 5 passed =="


# ---------------------------------------------------------------
# Test 6: SANLK_HOSTID_BUSY — host_id conflict with an active LV
#
# Regression test for a sanlock bug where
# delta_caw_lease_acquire() took a host_id that another live host
# was still renewing, so a lockstart using a duplicate host_id
# succeeded instead of failing with SANLK_HOSTID_BUSY.  Both hosts
# then shared the host_id, and both could activate the same LV
# exclusively and write to it.  (The non-caw path refused the same
# lockstart with "host_id is being used by another host".)
#
# With node1 holding the lockspace (host_id 1) and an LV active
# exclusive with data written to it, give node2 the same host_id
# and attempt lockstart on node2.  The lockstart must fail with
# SANLK_HOSTID_BUSY, node1 must be unaffected (its LV stays
# active, its data is unchanged, and lock operations still work),
# and exclusive locking must work normally afterwards.
#
# This exercises the caw delta lease acquire path on caw configs
# and the classic delta lease acquire path on nocaw configs.
# ---------------------------------------------------------------

echo "== Test 6: host_id conflict with an active LV =="

# sanlock identifies hosts by host name (product_uuid.nodename)
# to detect two hosts using the same host_id.  The test requires
# the two nodes to have distinct host names.
n1_puuid=$(noden 1 "cat /sys/devices/virtual/dmi/id/product_uuid 2>/dev/null" | tr -d ' ')
n2_puuid=$(noden 2 "cat /sys/devices/virtual/dmi/id/product_uuid 2>/dev/null" | tr -d ' ')
n1_hname=$(noden 1 "uname -n" | tr -d ' ')
n2_hname=$(noden 2 "uname -n" | tr -d ' ')

if [ -n "$n1_puuid" ] && [ "$n1_puuid" = "$n2_puuid" ] && [ "$n1_hname" = "$n2_hname" ]; then
    echo "SKIP Test 6: nodes 1 and 2 have the same product_uuid and host name"
    exit 0
fi

node1 vgcreate --shared testvg $dev1 $dev2
node1 lvcreate -l10 -n lv1 testvg
node1 lvchange -aey testvg/lv1
verify_lv_active_on 1 testvg lv1

# Write data to the LV from node1 and save a checksum of the whole
# LV, read with O_DIRECT so the page cache cannot hide data that
# another host may have written to the shared storage.
noden 1 "dd if=/dev/urandom of=/dev/testvg/lv1 bs=1M count=8 conv=fsync"
sum1=$(noden 1 "dd if=/dev/testvg/lv1 bs=1M iflag=direct | md5sum" | awk '{print $1}')
if [ -z "$sum1" ]; then
    echo "ERROR: could not read checksum of testvg/lv1 on node1"
    exit 1
fi
echo "testvg/lv1 checksum on node1: $sum1"

# Set node2's host_id to 1 (same as node1) and restart lvmlockd
noden 2 "cp /etc/lvm/lvmlocal.conf /etc/lvmlocal.conf.bak"
noden 2 "sed -i 's/host_id = .*/host_id = 1/' /etc/lvm/lvmlocal.conf"
noden 2 systemctl restart $LOCKD_SERVICE
sleep 2

rc=0
noden 2 "vgchange --lockstart testvg 2>&1" > out || rc=$?
cat out
if [ "$rc" -eq 0 ]; then
    echo "ERROR: expected lockstart to fail with host_id conflict"
    exit 1
fi
if ! grep -q 'host_id.*being used' out; then
    echo "ERROR: expected 'host_id is being used by another host' error"
    exit 1
fi
echo "SANLK_HOSTID_BUSY error message verified"

# If the lockstart had wrongly succeeded and taken node1's host_id,
# node1's sanlock lease renewals would now be failing.  Allow time
# for that to appear before checking that node1 is unaffected.
sleep $((4 * ${CLUSTER_SANLOCK_IO_TIMEOUT:-10} + 2))

verify_lv_active_on 1 testvg lv1

sum2=$(noden 1 "dd if=/dev/testvg/lv1 bs=1M iflag=direct | md5sum" | awk '{print $1}')
if [ -z "$sum2" ] || [ "$sum2" != "$sum1" ]; then
    echo "ERROR: testvg/lv1 data on node1 changed during the host_id conflict"
    exit 1
fi
echo "testvg/lv1 data on node1 unchanged"

# Lock operations on node1 require its sanlock lease to be renewed
# successfully; lvmlockd fails lock requests when lease renewal fails.
node1 lvchange -an testvg/lv1
node1 lvchange -aey testvg/lv1
verify_lv_active_on 1 testvg lv1
echo "node1 lock operations still working"

# Restore node2's host_id and restart lvmlockd
noden 2 "cp /etc/lvm/lvmlocal.conf.bak /etc/lvm/lvmlocal.conf"
noden 2 systemctl restart $LOCKD_SERVICE
sleep 2

node2 vgchange --lockstart testvg

verify_lv_active_on 1 testvg lv1

# Exclusive locking must still be enforced between the nodes
noden 2 not lvchange -aey testvg/lv1
verify_lv_not_active_on 2 testvg lv1

node1 lvchange -an testvg/lv1
node2 lvchange -aey testvg/lv1
verify_lv_active_on 2 testvg lv1

# The data node1 wrote is intact when read from node2
sum3=$(noden 2 "dd if=/dev/testvg/lv1 bs=1M iflag=direct | md5sum" | awk '{print $1}')
if [ -z "$sum3" ] || [ "$sum3" != "$sum1" ]; then
    echo "ERROR: testvg/lv1 data changed when read from node2"
    exit 1
fi

node2 lvchange -an testvg/lv1
cleanup_vg testvg

echo "== Test 6 passed =="


exit 0
