#!/bin/bash
# Test that BFD sends from a source port in 49152-65535, as RFC 5881 section 4 requires.
#
# The container's own port range ends below 49152, so a port that the kernel
# chose fails the test.
#
# Usage: test-bfd-source-port.sh <directory with the BIRD binaries> <4|6>

set -euo pipefail

BINDIR=$1
FAMILY=$2

IMAGE=alpine:3.17
NAME=bird-bfd-port-test-$$
LOG=/var/log/bird-test.log

if [ "$FAMILY" = 4 ]; then
	BIRD=/bird
	PREFIX=10.252.0.
else
	BIRD=/bird6
	PREFIX=fd00:252::
fi

cleanup() {
	docker rm -f "$NAME" >/dev/null 2>&1 || true
	docker network rm "$NAME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

# BFD binds the sockets that it sends from to the local address.
source_ports() {
	docker exec "$NAME" netstat -uanW | awk -v a="${PREFIX}11:" 'index($4, a) == 1 { print substr($4, length(a) + 1) }'
}

docker network create --ipv6 --subnet 10.252.0.0/24 --subnet fd00:252::/64 "$NAME" >/dev/null
docker run -d --name "$NAME" --network "$NAME" --ip 10.252.0.11 --ip6 fd00:252::11 \
	--sysctl net.ipv4.ip_local_port_range="32768 40000" \
	--cap-add NET_ADMIN --entrypoint /bin/sleep "$IMAGE" 3600 >/dev/null
docker cp "$BINDIR/." "$NAME:/" >/dev/null
docker exec -i "$NAME" sh -c 'cat > /etc/bird-test.conf' <<EOC
router id 10.252.0.11;
log "$LOG" all;
protocol device { }
protocol bfd {
  neighbor ${PREFIX}12 dev "eth0";
  neighbor ${PREFIX}13 local ${PREFIX}11 multihop on;
}
EOC
docker exec "$NAME" $BIRD -c /etc/bird-test.conf -s /var/run/bird-test.ctl

echo "== IPv$FAMILY: single-hop and multi-hop BFD send from the high port range"
for _ in $(seq 50); do
	ports=$(source_ports)
	[ "$(wc -w <<<"$ports")" -ge 2 ] && break
	sleep 0.2
done
if [ "$(wc -w <<<"$ports")" != 2 ]; then
	echo "FAIL: want 2 source ports, got: $(xargs <<<"$ports")" >&2
	docker exec "$NAME" cat $LOG >&2
	exit 1
fi
for port in $ports; do
	if [ "$port" -lt 49152 ]; then
		echo "FAIL: source port $port is below 49152" >&2
		exit 1
	fi
done

echo "PASS: IPv$FAMILY, source ports $(xargs <<<"$ports")"
