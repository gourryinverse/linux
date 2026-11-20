# SPDX-License-Identifier: GPL-2.0
# shellcheck shell=bash disable=SC2034
# Helpers shared by the kmem_private*.sh selftests, sourced after
# ../kselftest/ktap_helpers.sh.
#
# DAX_KMEM_TEST_DEV=<daxX.Y|auto> opts into reconfiguring a device-dax
# instance as private kmem memory. "auto" only uses a device already bound
# to kmem whose memory is not online. A named device is used whatever its
# driver and state: a device bound to another driver, such as device_dax, is
# handed to the page allocator and its contents are lost. Either is restored
# on exit.
#
# The tests assume exclusive use of the machine and of the device: no other
# test instance, and no other user of the device or of the system-wide
# settings they change (memory auto-onlining, HugeTLB pools, cgroup
# controllers).
#
# pn_setup() sets D to the sysfs directory of that device and PN to its node.
# Scripts restore the system with pn_cleanup() on exit.

DAX_BASE=/sys/bus/dax/devices
NODE_BASE=/sys/devices/system/node
MEM_BASE=/sys/devices/system/memory
CGROOT=/sys/fs/cgroup

# Whether nodelist $1 (e.g. "0-2,4") contains node $2.
pn_nodelist_has()
{
	local nid=$2 token low high

	for token in ${1//,/ }; do
		low=${token%-*}
		high=${token#*-}
		if [ "$nid" -ge "$low" ] 2>/dev/null &&
		   [ "$nid" -le "$high" ] 2>/dev/null; then
			return 0
		fi
	done
	return 1
}

# Whether node $1 is in the node state list $2, e.g. has_memory.
pn_node_in()
{
	[ -r "$NODE_BASE/$2" ] &&
		pn_nodelist_has "$(cat "$NODE_BASE/$2")" "$1"
}

pn_node_is_private()
{
	pn_node_in "$1" has_private_memory
}

# Whether memory hot-remove is supported, which unplugging kmem memory needs.
pn_hotremove_supported()
{
	local f

	for f in "$MEM_BASE"/memory*/removable; do
		[ "$(cat "$f" 2>/dev/null)" = 1 ]
		return
	done
	return 1
}

# Turn memory auto-onlining off for the rest of the test, so that binding kmem
# adds memory offline. pn_cleanup() restores the recorded policy.
pn_auto_online_off()
{
	[ -z "${PN_AUTO_ONLINE:-}" ] || return 0
	PN_AUTO_ONLINE=$(cat "$MEM_BASE/auto_online_blocks" 2>/dev/null) ||
		return 1
	if ! echo offline > "$MEM_BASE/auto_online_blocks" 2>/dev/null; then
		PN_AUTO_ONLINE=
		return 1
	fi
}

pn_auto_online_restore()
{
	[ -n "${PN_AUTO_ONLINE:-}" ] || return 0
	echo "$PN_AUTO_ONLINE" > "$MEM_BASE/auto_online_blocks" 2>/dev/null ||
		return 1
	PN_AUTO_ONLINE=
}

# Record the original configuration of device $1, bound to driver $2, for
# pn_unbind_kmem_private().
pn_record_kmem()
{
	# Binding the recorded device again keeps its original configuration.
	[ "${PN_DEV:-}" != "$1" ] || return 0
	PN_DEV=$1
	PN_ORIG_DRIVER=$2
	PN_ORIG_STATE=$(cat "$1/state" 2>/dev/null)
	PN_ORIG_PRIVATE=$(cat "$1/private" 2>/dev/null)
	PN_NEW_ID=
}

# Bind device $1 to kmem, adding an ID only if kmem does not match it yet.
# The probe adds the device's memory offline, as pn_setup() turned
# auto-onlining off: memory onlined as common may not unplug again to select
# private mode.
pn_kmem_bind()
{
	local name=$1

	echo "$name" > /sys/bus/dax/drivers/kmem/bind 2>/dev/null && return 0
	echo "$name" > /sys/bus/dax/drivers/kmem/new_id || return 1
	PN_NEW_ID=1
}

# Move device $1 from driver $2 to kmem and online it as private memory on
# node $3.
pn_online_private()
{
	local dev=$1 driver=$2 nid=$3 name

	name=$(basename "$dev")
	if [ "$driver" = kmem ]; then
		echo unplugged > "$dev/state" || return 1
	elif [ -n "$driver" ]; then
		echo "$name" > "/sys/bus/dax/drivers/$driver/unbind" || return 1
	fi
	# A private node holds the memory of this device only.
	if pn_node_in "$nid" has_memory; then
		return 1
	fi
	if [ "$driver" != kmem ]; then
		pn_kmem_bind "$name" || return 1
	fi
	echo unplugged > "$dev/state" &&
		echo 1 > "$dev/private" &&
		echo online_movable > "$dev/state" &&
		pn_node_is_private "$nid"
}

# Online device $1 as private kmem memory, or return 1 if it is unusable.
pn_bind_kmem_private()
{
	local dev=$1 name driver nid state

	name=$(basename "$dev")
	nid=$(cat "$dev/target_node" 2>/dev/null) || return 1
	driver=$(basename "$(readlink "$dev/driver" 2>/dev/null)" 2>/dev/null)
	state=$(cat "$dev/state" 2>/dev/null)
	# Converting any other device to kmem must be asked for by name.
	if [ "$DAX_KMEM_TEST_DEV" = auto ] && [ "$driver" != kmem ]; then
		return 1
	fi
	if [ "$driver" = kmem ] && [ "$state" != unplugged ] &&
	   [ "$state" != offline ]; then
		# Leave online kmem memory alone unless it is ours or was named.
		if [ "$DAX_KMEM_TEST_DEV" = auto ] &&
		   [ "${PN_DEV:-}" != "$dev" ]; then
			return 1
		fi
		if [ "$(cat "$dev/private" 2>/dev/null)" = 1 ] &&
		   pn_node_is_private "$nid"; then
			pn_record_kmem "$dev" "$driver"
			return 0
		fi
	elif pn_node_in "$nid" has_memory; then
		return 1
	fi

	pn_record_kmem "$dev" "$driver"
	if ! pn_online_private "$dev" "$driver" "$nid" 2>/dev/null; then
		pn_unbind_kmem_private || ktap_print_msg "cannot restore $name"
		return 1
	fi
}

# Restore the device recorded by pn_bind_kmem_private(), if any. Every step
# must succeed before the record is dropped; otherwise keep it, so that a
# later call can retry, and fail.
pn_unbind_kmem_private()
{
	local dev=${PN_DEV:-} name driver

	[ -n "$dev" ] || return 0
	name=$(basename "$dev")
	driver=$(basename "$(readlink "$dev/driver" 2>/dev/null)" 2>/dev/null)
	if [ "$driver" = kmem ]; then
		echo unplugged > "$dev/state" 2>/dev/null || return 1
		if [ -n "$PN_ORIG_PRIVATE" ] &&
		   [ "$(cat "$dev/private" 2>/dev/null)" != "$PN_ORIG_PRIVATE" ]; then
			echo "$PN_ORIG_PRIVATE" > "$dev/private" 2>/dev/null ||
				return 1
		fi
	fi
	if [ "$PN_ORIG_DRIVER" = kmem ]; then
		case "$PN_ORIG_STATE" in
		unplugged) ;;
		offline)
			# Probing with auto-onlining off adds the blocks offline.
			if [ "$driver" = kmem ]; then
				echo "$name" > /sys/bus/dax/drivers/kmem/unbind \
					2>/dev/null || return 1
			fi
			echo "$name" > /sys/bus/dax/drivers/kmem/bind \
				2>/dev/null || return 1
			;;
		*)
			echo "$PN_ORIG_STATE" > "$dev/state" 2>/dev/null ||
				return 1
			;;
		esac
		PN_DEV=
		return 0
	fi
	if [ "$driver" = kmem ]; then
		echo "$name" > /sys/bus/dax/drivers/kmem/unbind 2>/dev/null ||
			return 1
	fi
	if [ -n "$PN_NEW_ID" ]; then
		echo "$name" > /sys/bus/dax/drivers/kmem/remove_id 2>/dev/null ||
			return 1
		PN_NEW_ID=
	fi
	if [ -n "$PN_ORIG_DRIVER" ] && [ ! -e "$dev/driver" ]; then
		echo "$name" > "/sys/bus/dax/drivers/$PN_ORIG_DRIVER/bind" \
			2>/dev/null || return 1
	fi
	PN_DEV=
}

# Restore the device and memory auto-onlining, for the EXIT trap.
pn_cleanup()
{
	local rc=0

	if ! pn_unbind_kmem_private; then
		ktap_print_msg "cannot restore ${PN_DEV:-the device}"
		rc=1
	fi
	pn_auto_online_restore || rc=1
	return "$rc"
}

pn_skip()
{
	ktap_skip_all "$1"
	exit "$KSFT_SKIP"
}

# An explicitly selected device must provision, auto may find none.
pn_skip_or_fail()
{
	if [ "$DAX_KMEM_TEST_DEV" = auto ]; then
		pn_skip "$1"
	fi
	ktap_exit_fail_msg "$1"
}

# Print the KTAP header, check the prerequisites and bind a private kmem
# device, setting D and PN.
pn_setup()
{
	local dev nid

	ktap_print_header
	[ "$(id -u)" = 0 ] || pn_skip "must be run as root"
	[ -n "${DAX_KMEM_TEST_DEV:-}" ] ||
		pn_skip "set DAX_KMEM_TEST_DEV=<daxX.Y|auto> to select a test device"
	[ -e "$NODE_BASE/has_private_memory" ] ||
		pn_skip "kernel lacks private memory nodes"
	# kmem's private attribute needs memory hot-remove to change mode.
	pn_hotremove_supported || pn_skip "kernel lacks memory hot-remove"
	# Loading kmem probes matching devices: keep their memory offline.
	pn_auto_online_off || pn_skip "cannot turn memory auto-onlining off"
	modprobe -q kmem 2>/dev/null
	[ -d /sys/bus/dax/drivers/kmem ] || pn_skip "dax kmem driver unavailable"

	for dev in "$DAX_BASE"/dax*; do
		if [ "$DAX_KMEM_TEST_DEV" != auto ] &&
		   [ "$(basename "$dev")" != "$DAX_KMEM_TEST_DEV" ]; then
			continue
		fi
		nid=$(cat "$dev/target_node" 2>/dev/null) || continue
		[ "$nid" -ge 0 ] 2>/dev/null || continue
		if ! pn_bind_kmem_private "$dev"; then
			# Only one device can be recorded for restoring.
			[ -z "${PN_DEV:-}" ] ||
				ktap_exit_fail_msg "cannot restore $(basename "$dev")"
			continue
		fi
		D=$dev
		PN=$nid
		return 0
	done
	pn_skip_or_fail "no private kmem device"
}

# Set COMMON to the first $1 nodes with common memory.
pn_find_common_nodes()
{
	local node nid

	COMMON=()
	for node in "$NODE_BASE"/node[0-9]*; do
		nid=${node##*node}
		pn_node_in "$nid" has_common_memory || continue
		COMMON+=("$nid")
		[ "${#COMMON[@]}" = "$1" ] && return 0
	done
	pn_skip "requires $1 common memory node(s)"
}

# The helper tools pass node masks as a single unsigned long.
pn_require_mask_nodes()
{
	local nid bits

	bits=$(getconf LONG_BIT)
	for nid in "$@"; do
		[ "$nid" -lt "$bits" ] ||
			pn_skip "node $nid does not fit the helper node mask"
	done
}

# Create cgroup $1 with the cpuset controller enabled and all CPUs.
pn_cpuset_cgroup()
{
	[ "$(stat -fc %T "$CGROOT" 2>/dev/null)" = cgroup2fs ] ||
		pn_skip "requires cgroup v2"
	grep -qw cpuset "$CGROOT/cgroup.controllers" 2>/dev/null ||
		pn_skip "cpuset controller unavailable"
	# Left enabled afterwards: other cgroups may come to use it.
	if ! grep -qw cpuset "$CGROOT/cgroup.subtree_control"; then
		echo +cpuset > "$CGROOT/cgroup.subtree_control" 2>/dev/null ||
			pn_skip "cannot enable cpuset controller"
	fi
	if ! mkdir "$1" ||
	   ! cat "$CGROOT/cpuset.cpus.effective" > "$1/cpuset.cpus"; then
		ktap_exit_fail_msg "cannot create $1"
	fi
}

# Remove the cgroups $@ made by pn_cpuset_cgroup().
pn_cpuset_cleanup()
{
	local cg

	for cg in "$@"; do
		[ -d "$cg" ] || continue
		rmdir "$cg" 2>/dev/null || ktap_print_msg "cannot remove $cg"
	done
}
