#!/bin/bash
# Test the "bfd admin down" BGP option and CLI command with three routers.
#
#   a  marks both neighbors and runs the command
#   b  marks a, so it must keep its BGP session and a's route
#   c  does not mark a, so it must drop its BGP session
#
# The routers run in Alpine, because the test needs a shell and only the amd64
# BIRD image has one.
#
# Usage: test-bfd-admin-down.sh <directory with the BIRD binaries> <4|6>

set -euo pipefail

BINDIR=$1
FAMILY=$2

IMAGE=alpine:3.17
NET=bird-bfd-test-$$
SOCK=/var/run/bird-test.ctl
PIDFILE=/var/run/bird-test.pid
LOG=/var/log/bird-test.log

if [ "$FAMILY" = 4 ]; then
	BIRD=/bird
	PREFIX=10.251.0.
	ROUTE=10.250.1.0/24
else
	BIRD=/bird6
	PREFIX=fd00:251::
	ROUTE=fd00:250:1::/64
fi

addr() { echo "${PREFIX}1$1"; }
name() { echo "$NET-$1"; }
cli() { local r=$1; shift; docker exec "$(name "$r")" /birdcl -s $SOCK "$@"; }

cleanup() {
	docker rm -f "$(name 1)" "$(name 2)" "$(name 3)" >/dev/null 2>&1 || true
	docker network rm "$NET" >/dev/null 2>&1 || true
}
trap cleanup EXIT

fail() {
	echo "FAIL: $*" >&2
	for r in 1 2 3; do
		echo "--- router $r" >&2
		docker inspect "$(name "$r")" >/dev/null 2>&1 || continue
		# The test may have stopped BIRD, and a stopped BIRD never answers birdcl.
		docker exec "$(name "$r")" sh -c "kill -CONT \$(cat $PIDFILE)" >&2 || true
		cli "$r" show protocols >&2 || true
		cli "$r" show bfd sessions >&2 || true
		docker exec "$(name "$r")" cat $LOG >&2 || true
	done
	exit 1
}

# wait_for <description> <command...>: retry the command for up to 30 seconds.
wait_for() {
	local what=$1
	shift
	for _ in $(seq 150); do
		if "$@" >/dev/null 2>&1; then
			return 0
		fi
		sleep 0.2
	done
	fail "timed out waiting for: $what"
}

bgp_established() { cli "$1" show protocols "$2" | grep -q Established; }
# The negative checks need a reply that names the state, so a failed query does not pass them.
bgp_not_established() {
	cli "$1" show protocols "$2" | awk -v p="$2" '$1 == p { found = 1; if (/Established/) est = 1 } END { exit !(found && !est) }'
}
bfd_state() { cli "$1" show bfd sessions | awk -v a="$(addr "$2")" '$1 == a { print $3 }'; }
bfd_is() { [ "$(bfd_state "$1" "$2")" = "$3" ]; }
has_route() { cli "$1" show route "$ROUTE" | grep -q "$ROUTE"; }
has_no_route() { cli "$1" show route "$ROUTE" | grep -q "Network not in table"; }
bfd_interval_is() { cli "$1" show bfd sessions | awk -v a="$(addr "$2")" -v i="$3" '$1 == a && $(NF-1) == i { ok = 1 } END { exit !ok }'; }
logged() { docker exec "$(name "$1")" grep -q "$2" $LOG; }
# BGP can also log this while the sessions come up, so only lines after the first AdminDown count.
bfd_failure_logged() { docker exec "$(name "$1")" sed -n '/sent AdminDown/,$p' $LOG | grep "BFD session down" >/dev/null; }

# peer <local> <remote> <marked>: one BGP protocol block.
# Only router a connects, because two connections at once collide and reset the session.
peer() {
	cat <<EOF
protocol bgp to_$2 {
  debug { events };
  local as 6450$1;
  neighbor $(addr "$2") as 6450$2;
  source address $(addr "$1");
  multihop;
  passive $([ "$1" = 1 ] && echo off || echo on);
  bfd on;
  bfd admin down $3;
  graceful restart on;
  import all;
  export where source = RTS_STATIC;
}
EOF
}

# config <router> [<BFD interval>]
config() {
	cat <<EOF
router id 10.251.0.1$1;
log "$LOG" all;
protocol device { }
protocol bfd {
  multihop { interval ${2:-300 ms}; multiplier 3; };
}
EOF
	case $1 in
	1)
		echo "protocol static { route $ROUTE blackhole; }"
		peer 1 2 on
		peer 1 3 on
		;;
	2) peer 2 1 on ;;
	3) peer 3 1 off ;;
	esac
}

write_config() { config "$@" | docker exec -i "$(name "$1")" sh -c 'cat > /etc/bird-test.conf'; }

docker network create --ipv6 --subnet 10.251.0.0/24 --subnet fd00:251::/64 "$NET" >/dev/null

for r in 1 2 3; do
	docker run -d --name "$(name "$r")" --network "$NET" \
		--ip "10.251.0.1$r" --ip6 "fd00:251::1$r" \
		--cap-add NET_ADMIN --entrypoint /bin/sleep "$IMAGE" 3600 >/dev/null
	docker cp "$BINDIR/." "$(name "$r"):/" >/dev/null
	write_config "$r"
	docker exec "$(name "$r")" $BIRD -c /etc/bird-test.conf -s $SOCK -P $PIDFILE
done

echo "== IPv$FAMILY: sessions come up"
wait_for "BGP a-b" bgp_established 1 to_2
wait_for "BGP a-c" bgp_established 1 to_3
for pair in "1 2" "1 3" "2 1" "3 1"; do
	# shellcheck disable=SC2086
	wait_for "BFD Up on $pair" bfd_is $pair Up
done
wait_for "route on b" has_route 2
wait_for "route on c" has_route 3

echo "== a restricted client may not run the command"
cli 1 -r bfd admin down | grep -q "Access denied" || fail "restricted client was not refused"
bfd_is 1 2 Up || fail "restricted command changed a session"

echo "== the command reports the sessions and the detection time"
reply=$(cli 1 bfd admin down | tail -1)
want="bfd1: 2 sessions set to AdminDown, detection time 900 ms"
[ "$reply" = "$want" ] || fail "reply was '$reply', want '$want'"
bfd_is 1 2 AdminDown || fail "session a-b is not AdminDown"

echo "== b keeps BGP, c drops it"
wait_for "BFD Down on b" bfd_is 2 1 Down
wait_for "c to drop BGP" bgp_not_established 3 to_1
wait_for "c to lose the route" has_no_route 3
logged 2 "sent AdminDown" || fail "b did not log the AdminDown"
# c's log shows the failure. Its BFD state does not stay Down, because BGP asks for a new session at once.
bfd_failure_logged 3 || fail "c did not log a BFD failure"
sleep 2
bfd_failure_logged 2 && fail "b treated AdminDown as a failure"
bgp_established 2 to_1 || fail "b dropped BGP"
bgp_established 1 to_2 || fail "a dropped BGP to b"
has_route 2 || fail "b lost the route"

echo "== a second run has nothing to wait for"
# c closed BGP, which gave a a new session to c. Stop c so that it stays Down.
docker rm -f "$(name 3)" >/dev/null
wait_for "BFD Down on a for c" bfd_is 1 3 Down
reply=$(cli 1 bfd admin down | tail -1)
want="bfd1: 2 sessions set to AdminDown, detection time 0 ms"
[ "$reply" = "$want" ] || fail "reply was '$reply', want '$want'"

echo "== restarting the BFD protocol leaves AdminDown"
cli 1 restart bfd1 >/dev/null
wait_for "BFD Up on a" bfd_is 1 2 Up
wait_for "BFD Up on b" bfd_is 2 1 Up
bgp_established 2 to_1 || fail "b dropped BGP while a's BFD restarted"

echo "== the detection time uses an interval that b has not confirmed yet"
write_config 1 "3 s"
cli 1 configure >/dev/null
wait_for "the 3 s interval on a" bfd_interval_is 1 2 3.000
# A stopped b cannot confirm the next change. a's own hold timer is now 9 s, so a stays Up.
docker exec "$(name 2)" sh -c "kill -STOP \$(cat $PIDFILE)"
write_config 1 "4 s"
cli 1 configure >/dev/null
bfd_is 1 2 Up || fail "session a-b went down too early"
bfd_interval_is 1 2 3.000 || fail "b confirmed the new interval"
reply=$(cli 1 bfd admin down | tail -1)
want="bfd1: 2 sessions set to AdminDown, detection time 12000 ms"
[ "$reply" = "$want" ] || fail "reply was '$reply', want '$want'"
docker exec "$(name 2)" sh -c "kill -CONT \$(cat $PIDFILE)"
write_config 1
cli 1 configure >/dev/null
cli 1 restart bfd1 >/dev/null
wait_for "BFD Up on a" bfd_is 1 2 Up
wait_for "BFD Up on b" bfd_is 2 1 Up
wait_for "the 300 ms interval on a" bfd_interval_is 1 2 0.300

echo "== b keeps the route when a is killed after AdminDown"
cli 1 bfd admin down | grep -q "detection time 900 ms" || fail "no detection time after the BFD restart"
wait_for "BFD Down on b" bfd_is 2 1 Down
docker exec "$(name 1)" sh -c "kill -9 \$(cat $PIDFILE)"
wait_for "b to see BGP close" bgp_not_established 2 to_1
# a's last packets carried its idle TX interval of 1 s, so b's hold timer is 3 s. Wait past it.
sleep 4
bfd_failure_logged 2 && fail "b treated AdminDown as a failure"
has_route 2 || fail "b lost the route"

echo "PASS: IPv$FAMILY"
