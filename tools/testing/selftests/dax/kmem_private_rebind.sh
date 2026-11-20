#!/bin/bash
# SPDX-License-Identifier: GPL-2.0
#
# Check memory policies on private kmem memory while a cgroup-v2 cpuset is
# reshaped, tasks move between cpusets, and the node is hotplugged. Each case
# starts kmem_private_rebind_tool, changes the cpuset or the node, and sends
# the tool SIGUSR1 to check where its memory went.
#
# Needs root, DAX_KMEM_TEST_DEV=<daxX.Y|auto> (see private_node_common.sh),
# two common memory nodes and the cgroup-v2 cpuset controller.

# shellcheck disable=SC1091
DIR="$(dirname "$(readlink -f "$0")")"
. "$DIR"/../kselftest/ktap_helpers.sh
. "$DIR"/private_node_common.sh

TOOL="$DIR/kmem_private_rebind_tool"
CG="$CGROOT/kmem-private-rebind-$$"
CGCOMMON="$CGROOT/kmem-private-rebind-common-$$"
OUT=$(mktemp)

# CHILD is the timeout wrapper and TARGET the tool, which may be its child.
# Wait for both, so that no mapper is left in a cgroup or on the device.
stop_tool()
{
	local i

	[ -n "${TARGET:-}" ] && kill "$TARGET" 2>/dev/null
	[ -n "${CHILD:-}" ] && kill "$CHILD" 2>/dev/null
	[ -n "${CHILD:-}" ] && wait "$CHILD" 2>/dev/null
	for ((i = 0; i < 100; i++)); do
		[ -n "${TARGET:-}" ] && kill -0 "$TARGET" 2>/dev/null || break
		sleep 0.1
	done
	TARGET=
	CHILD=
}

# shellcheck disable=SC2317 # invoked by the EXIT trap
cleanup()
{
	stop_tool
	rm -f "$OUT"
	pn_cpuset_cleanup "$CG" "$CGCOMMON"
	pn_cleanup
}
trap cleanup EXIT

wait_output()
{
	local pattern=$1 i

	for ((i = 0; i < 100; i++)); do
		grep -q "$pattern" "$OUT" && return 0
		kill -0 "$CHILD" 2>/dev/null || break
		sleep 0.1
	done
	return 1
}

# Start the tool in mode $1, inside cgroup $2, or the root cgroup if none is
# given, and wait until it is ready for the first SIGUSR1. $3 and $4 select
# the tool's common nodes, COMMON[0] and COMMON[1] by default.
start_tool()
{
	local mode=$1 cg=${2:-$CGROOT} c1=${3:-${COMMON[0]}} c2=${4:-${COMMON[1]}}

	: > "$OUT"
	timeout 60 sh -ec "echo \$\$ > '$cg/cgroup.procs'; exec '$TOOL' \
		'$mode' '$PN' '$c1' '$c2'" > "$OUT" 2>&1 &
	CHILD=$!
	wait_output '^ready pid=' || return 1
	TARGET=$(sed -n 's/^ready pid=//p' "$OUT")
}

# Signal the tool to check stage $1 and report its result as test $2.
# Returns 1 on a missing or failed stage.
report_stage()
{
	local stage=$1 name=$2 line

	if ! kill -USR1 "$TARGET" || ! wait_output "^stage=$stage "; then
		ktap_print_msg "no answer from the tool"
		ktap_test_fail "$name"
		return 1
	fi
	line=$(grep "^stage=$stage " "$OUT")
	ktap_print_msg "$line"
	if grep -q 'ok=1$' <<<"$line"; then
		ktap_test_pass "$name"
	else
		ktap_test_fail "$name"
		return 1
	fi
}

# Run task policy mode $1 in the cpuset across one cpuset.mems change, from
# $2 to $3, with the tool's common nodes $4 and $5. The tool's result is the
# last line of $OUT.
run_task_policy()
{
	local before=${2:-${COMMON[0]},$PN} after=${3:-${COMMON[1]},$PN}

	if ! echo "$before" > "$CG/cpuset.mems" ||
	   ! start_tool "$1" "$CG" "${4:-}" "${5:-}" ||
	   ! echo "$after" > "$CG/cpuset.mems" ||
	   ! kill -USR1 "$TARGET" || ! wait "$CHILD"; then
		stop_tool
		echo "tool failed" >> "$OUT"
		return 1
	fi
	CHILD=
	TARGET=
}

# Allow or revoke the private node at stage $2, by attaching the tool to
# another cpuset or by writing mask $3 to cpuset.mems, for action $1.
transition_cpuset()
{
	local action=$1 stage=$2 mask=$3

	case "$action:$stage" in
	attach:1) echo "$TARGET" > "$CGCOMMON/cgroup.procs" ;;
	attach:*) echo "$TARGET" > "$CG/cgroup.procs" ;;
	*) echo "$mask" > "$CG/cpuset.mems" ;;
	esac
}

# A private binding in tool mode $1 while its cpuset allows, revokes and
# allows the private node again, by action reshape or attach.
run_private_transitions()
{
	local mode=$1 label=$2 action=${3:-reshape}
	local stage mask name cg= ready=false
	local titles=("keeps private pages and placement while the node stays allowed"
		"keeps private pages and uses common placement when access is revoked"
		"restores the original private request when access returns")

	mask="${COMMON[0]},$PN"
	[ "$action" = attach ] && mask="${COMMON[1]},$PN"
	# Shared-policy parents and task-attachment tools start at the root.
	if [ "$mode" = private-anon ] && [ "$action" = reshape ]; then
		cg=$CG
	fi
	if ! echo "$mask" > "$CG/cpuset.mems"; then
		ktap_print_msg "cannot set cpuset.mems"
	elif ! start_tool "$mode" "$cg"; then
		ktap_print_msg "tool setup failed"
	elif [ "$mode" = private-shared ] && [ "$action" = reshape ] &&
	     ! echo "$TARGET" > "$CG/cgroup.procs"; then
		ktap_print_msg "cannot attach the mapper"
	else
		ready=true
	fi
	# The tool waits for one signal per stage: stop at the first stage that
	# fails to keep it from checking a later stage early.
	for stage in 0 1 2; do
		name="$label ${titles[$stage]}"
		mask=${COMMON[1]}
		[ "$stage" = 1 ] || mask+=",$PN"
		if [ "$ready" != true ]; then
			ktap_print_msg "tool is not running"
			ktap_test_fail "$name"
		elif ! transition_cpuset "$action" "$stage" "$mask"; then
			ktap_print_msg "cannot change the cpuset"
			ktap_test_fail "$name"
			ready=false
		elif ! report_stage "$stage" "$name"; then
			ready=false
		fi
	done
	if [ "$ready" = true ]; then
		wait "$CHILD"
		CHILD=
		TARGET=
	fi
	stop_tool
}

# Take the private node through stage $1: offline, common, offline, private.
retype_node()
{
	case "$1" in
	0|2) echo unplugged > "$D/state" ;;
	1) echo 0 > "$D/private" && echo online_movable > "$D/state" ;;
	3) echo 1 > "$D/private" && echo online_movable > "$D/state" ;;
	esac
}

# A private binding in tool mode $1 while its node is hotplugged and retyped.
run_private_retype()
{
	local mode=$1 label=$2
	local stage name ready=false
	local titles=("falls back while the private node is offline"
		"binds the original node when it returns as common memory"
		"falls back again after draining the common node"
		"restores private placement when the node returns as private memory")

	if ! echo "${COMMON[1]},$PN" > "$CG/cpuset.mems"; then
		ktap_print_msg "cannot set cpuset.mems"
	elif start_tool "$mode" "$CG"; then
		ready=true
	fi
	for stage in 0 1 2 3; do
		name="$label ${titles[$stage]}"
		if [ "$ready" != true ]; then
			ktap_print_msg "tool is not running"
			ktap_test_fail "$name"
		elif ! retype_node "$stage"; then
			ktap_print_msg "cannot hotplug $(basename "$D")"
			ktap_test_fail "$name"
			ready=false
		elif ! report_stage "$stage" "$name"; then
			ready=false
		fi
	done
	stop_tool
	# The remaining cases need the device back in private mode.
	pn_bind_kmem_private "$D" ||
		ktap_exit_fail_msg "cannot restore private mode on $(basename "$D")"
}

# A static binding in tool mode $1 of a common node that becomes private.
run_common_retype()
{
	local mode=$1 name=$2 line

	if ! echo unplugged > "$D/state" || ! echo 0 > "$D/private" ||
	   ! echo online_movable > "$D/state"; then
		ktap_print_msg "cannot provision common kmem memory"
		ktap_test_fail "$name"
		return
	fi
	if ! echo "${COMMON[0]},$PN" > "$CG/cpuset.mems"; then
		ktap_print_msg "cannot set cpuset.mems"
		ktap_test_fail "$name"
		return
	fi
	if ! start_tool "$mode" "$CG"; then
		ktap_print_msg "tool setup failed"
		ktap_test_fail "$name"
		stop_tool
		return
	fi
	if ! echo unplugged > "$D/state" || ! echo 1 > "$D/private" ||
	   ! echo online_movable > "$D/state" ||
	   ! echo "${COMMON[1]},$PN" > "$CG/cpuset.mems"; then
		ktap_print_msg "cannot retype kmem memory"
		ktap_test_fail "$name"
		stop_tool
		return
	fi
	kill -USR1 "$TARGET"
	if wait "$CHILD"; then
		line=$(tail -1 "$OUT")
		ktap_print_msg "$line"
		if grep -q 'ok=1$' <<<"$line"; then
			ktap_test_pass "$name"
		else
			ktap_test_fail "$name"
		fi
	else
		ktap_print_msg "tool failed or timed out"
		ktap_test_fail "$name"
	fi
	CHILD=
	TARGET=
}

pn_setup
[ -x "$TOOL" ] || pn_skip "kmem_private_rebind_tool not built"
"$TOOL" probe 0 0 0 ||
	pn_skip "move_pages() unavailable (CONFIG_NUMA_MIGRATION)"
pn_find_common_nodes 2
pn_require_mask_nodes "$PN" "${COMMON[@]}"
pn_cpuset_cgroup "$CG"
pn_cpuset_cgroup "$CGCOMMON"
echo "${COMMON[0]},$PN" > "$CG/cpuset.mems" ||
	ktap_exit_fail_msg "cannot set cpuset.mems of $CG"
echo "${COMMON[1]}" > "$CGCOMMON/cpuset.mems" ||
	ktap_exit_fail_msg "cannot set cpuset.mems of $CGCOMMON"

ktap_set_plan 26

run_task_policy interleave
line=$(tail -1 "$OUT")
ktap_print_msg "$line"
name="interleave policy cannot reacquire private memory on rebind"
if grep -q '^private=0 ' <<<"$line"; then
	ktap_test_pass "$name"
else
	ktap_test_fail "$name"
fi

run_task_policy bind
line=$(tail -1 "$OUT")
ktap_print_msg "$line"
name="positional cpuset migration excludes private memory"
if grep -q '^private=0 ' <<<"$line"; then
	ktap_test_pass "$name"
else
	ktap_test_fail "$name"
fi
name="removed common-node pages migrate to common fallback"
if grep -q ' new_common=64$' <<<"$line"; then
	ktap_test_pass "$name"
else
	ktap_test_fail "$name"
fi

# The task binds to COMMON[1], which the cpuset keeps when it drops the
# private node and adds COMMON[0].
run_task_policy bind "${COMMON[1]},$PN" "${COMMON[0]},${COMMON[1]}" \
	"${COMMON[1]}" "${COMMON[0]}"
line=$(tail -1 "$OUT")
ktap_print_msg "$line"
name="revoking the private node leaves pages on a retained common node"
if grep -q '^private=0 old_common=64 new_common=0$' <<<"$line"; then
	ktap_test_pass "$name"
else
	ktap_test_fail "$name"
fi

run_private_transitions private-anon "anonymous binding"
run_private_transitions private-shared \
	"shared binding across distinct mapper cpusets"
run_private_transitions private-anon \
	"anonymous binding across task attachment" attach
run_private_transitions private-shared \
	"shared binding across task attachment" attach
run_private_retype retype-anon "anonymous private binding"
run_private_retype retype-shared "shared private binding"
run_common_retype static \
	"shared common binding falls back after its node becomes private"
run_common_retype static-mixed \
	"shared common binding requires an allowed common target"

ktap_finished
