#!/bin/sh
# The shaped relay of the benchmarks, in front of the Samba container of
# the integration suites (test/integration/docker-compose.yml).
#
#   relay.sh build              build the image from this directory
#   relay.sh up                 start it on 127.0.0.1:$RELAY_PORT
#   relay.sh shape <profile>    apply a profile: lan, wifi, far, slow, wan
#   relay.sh rtt <profile>      print the profile's round trip in ms
#   relay.sh profiles           list the profiles
#   relay.sh clear              no shaping
#   relay.sh down               remove the container
#
# Environment: RELAY_NAME (dart-smb2-bench-relay), RELAY_PORT (1445),
# RELAY_IMAGE (dart-smb2-bench-relay), BENCH_NETWORK (integration_default),
# SAMBA_TARGET (samba:445, the compose service on that network).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
name=${RELAY_NAME:-dart-smb2-bench-relay}
port=${RELAY_PORT:-1445}
image=${RELAY_IMAGE:-dart-smb2-bench-relay}
network=${BENCH_NETWORK:-integration_default}
target=${SAMBA_TARGET:-samba:445}

# The profiles, in one place: the delay each way and the rate of the link.
# The round trip is twice the delay. slow and wan are the two links where
# the read window of the pipelined workers matters, which the first three
# keep well under 1 MiB of rate × round trip: a poor Wi-Fi, where 1 MiB
# is 420 ms behind which a stat waits, and a fast link with a long round
# trip, which 1 MiB would hold to half its rate.
profile() {
  case $1 in
    lan) echo '0.25ms 1gbit' ;;
    wifi) echo '2.5ms 300mbit' ;;
    far) echo '10ms 100mbit' ;;
    slow) echo '5ms 20mbit' ;;
    wan) echo '10ms 1gbit' ;;
    *) echo "relay.sh: unknown profile $1 (lan, wifi, far, slow, wan)" >&2; exit 64 ;;
  esac
}

rtt() {
  set -- $(profile "$1")
  echo "${1%ms}" | awk '{ print $1 * 2 }'
}

case ${1:-} in
  build)
    docker build -q -t "$image" "$here" >/dev/null ;;
  up)
    docker rm -f "$name" >/dev/null 2>&1 || true
    docker run -d --name "$name" --network "$network" --cap-add NET_ADMIN \
      -p "127.0.0.1:$port:445" "$image" \
      TCP-LISTEN:445,fork,reuseaddr,nodelay "TCP:$target,nodelay" >/dev/null ;;
  shape)
    set -- $(profile "$2")
    # A queue for each direction, as a link has: with one for both, the
    # replies to an upload would wait behind the bytes still going up.
    # What goes to the server's port 445 is the upstream.
    docker exec "$name" sh -ec '
      tc qdisc del dev eth0 root 2>/dev/null || true
      tc qdisc add dev eth0 root handle 1: prio bands 2 \
        priomap 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0 0
      tc qdisc add dev eth0 parent 1:1 netem delay "$1" rate "$2"
      tc qdisc add dev eth0 parent 1:2 netem delay "$1" rate "$2"
      tc filter add dev eth0 parent 1: protocol ip u32 \
        match ip protocol 6 0xff match ip dport 445 0xffff flowid 1:2
    ' relay "$1" "$2" ;;
  rtt)
    rtt "$2" ;;
  profiles)
    for p in lan wifi far slow wan; do
      echo "$p: $(profile "$p"), round trip $(rtt "$p") ms"
    done ;;
  clear)
    docker exec "$name" tc qdisc del dev eth0 root 2>/dev/null || true ;;
  down)
    docker rm -f "$name" >/dev/null 2>&1 || true ;;
  *)
    sed -n '2,15p' "$0" >&2
    exit 64 ;;
esac
