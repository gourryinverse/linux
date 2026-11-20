#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Check which MM services a private kmem node gets: no HugeTLB pool pages,
# but kswapd, kcompactd and per-node compaction and reclaim.
#
# Needs root and DAX_KMEM_TEST_DEV=<daxX.Y|auto>, see private_node_common.sh.

# shellcheck disable=SC1091
DIR="$(dirname "$(readlink -f "$0")")"
. "$DIR"/../kselftest/ktap_helpers.sh
. "$DIR"/private_node_common.sh

# Pool sizes to restore on exit, recorded before a pool is resized.
pool_before=
global_before=

cleanup()
{
	[ -z "$pool_before" ] || echo "$pool_before" > "$pool" 2>/dev/null
	[ -z "$global_before" ] || echo "$global_before" > "$global" 2>/dev/null
	pn_cleanup
}

# Switch the device to private mode $1 and online it again.
set_private()
{
	echo unplugged > "$D/state" 2>/dev/null &&
		echo "$1" > "$D/private" 2>/dev/null &&
		echo online_movable > "$D/state" 2>/dev/null
}

trap cleanup EXIT
pn_setup

ktap_set_plan 5

# Use the default size: a gigantic page may not fit the device at all.
hsize=$(awk '/^Hugepagesize:/ { print $2 }' /proc/meminfo)
pool="$NODE_BASE/node$PN/hugepages/hugepages-${hsize}kB/nr_hugepages"
global=/sys/kernel/mm/hugepages/hugepages-${hsize}kB/nr_hugepages
name_node="per-node HugeTLB pool growth skips private memory"
name_global="HugeTLB pool growth falls back to other nodes"
if [ -z "$hsize" ] || [ ! -w "$pool" ] || [ ! -w "$global" ]; then
	ktap_print_msg "HugeTLB pools unavailable"
	ktap_test_skip "$name_node"
	ktap_test_skip "$name_global"
else
	pool_before=$(cat "$pool")
	global_before=$(cat "$global")

	# Positive control: the same memory in common mode grows the pool.
	control=
	if set_private 0 && pn_node_in "$PN" has_common_memory &&
	   echo $((pool_before + 8)) > "$pool" 2>/dev/null; then
		control=$(cat "$pool")
	fi
	if ! echo "$pool_before" > "$pool" 2>/dev/null ||
	   ! set_private 1 || ! pn_node_is_private "$PN"; then
		ktap_exit_fail_msg "cannot restore private mode"
	fi

	if [ -z "$control" ] || [ "$control" -le "$pool_before" ]; then
		ktap_print_msg "the device cannot grow the pool in common mode"
		ktap_test_skip "$name_node"
	else
		echo $((pool_before + 8)) > "$pool" 2>/dev/null
		after=$(cat "$pool")
		echo "$pool_before" > "$pool" 2>/dev/null
		if [ "$after" = "$pool_before" ]; then
			ktap_test_pass "$name_node"
		else
			ktap_print_msg "private-node pool grew $pool_before->$after"
			ktap_test_fail "$name_node"
		fi
	fi

	echo $((global_before + 64)) > "$global" 2>/dev/null
	gafter=$(cat "$global")
	after=$(cat "$pool")
	echo "$global_before" > "$global" 2>/dev/null
	if [ "$gafter" -le "$global_before" ]; then
		ktap_print_msg "HugeTLB pool could not grow on any node"
		ktap_test_skip "$name_global"
	elif [ "$after" = "$pool_before" ]; then
		ktap_test_pass "$name_global"
	else
		ktap_print_msg "private-node pool grew $pool_before->$after"
		ktap_test_fail "$name_global"
	fi
fi

compact="$NODE_BASE/node$PN/compact"
name="kswapd and kcompactd run for the private node"
if ! pgrep -x "kswapd$PN" >/dev/null; then
	ktap_print_msg "kswapd$PN is not running"
	ktap_test_fail "$name"
elif [ ! -e "$compact" ]; then
	ktap_print_msg "kcompactd unavailable without compaction"
	ktap_test_skip "$name"
elif pgrep -x "kcompactd$PN" >/dev/null; then
	ktap_test_pass "$name"
else
	ktap_print_msg "kcompactd$PN is not running"
	ktap_test_fail "$name"
fi

name="private-node compaction is accepted"
if [ ! -e "$compact" ]; then
	ktap_print_msg "per-node compaction unavailable"
	ktap_test_skip "$name"
elif echo 1 > "$compact" 2>/dev/null; then
	ktap_test_pass "$name"
else
	ktap_test_fail "$name"
fi

reclaim="$NODE_BASE/node$PN/reclaim"
name="private-node reclaim is accepted"
if [ ! -e "$reclaim" ]; then
	ktap_print_msg "per-node reclaim unavailable"
	ktap_test_skip "$name"
elif err=$(export LC_ALL=C; echo 1M 2>&1 > "$reclaim"); then
	ktap_test_pass "$name"
elif [[ $err == *"Resource temporarily unavailable"* ]]; then
	# An idle node may have nothing to reclaim.
	ktap_test_pass "$name"
else
	ktap_print_msg "$err"
	ktap_test_fail "$name"
fi

ktap_finished
