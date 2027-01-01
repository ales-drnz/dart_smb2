#!/bin/bash
# rig.sh image|up|down|shape <rtt ms> <rate> [loss%]|clear|run <cmd...>
# A real Samba and a client container on docker's bridge, no relay: netem sits on both ends,
# half the round trip each way, with packets of 1500 bytes (tso, gso and gro off).
# Linux and macOS: the tools come from Dockerfile.tc, the share is a docker volume and the programs are
# copied into the client, so no file of the measure passes through the folders shared with a Mac.
N=${RIG:-smb83-perf}; H=$(cd "$(dirname "$0")" && pwd); W=${RIG_DIR:-$H}; TC=smb83-tc
PKG=${PKG:-$H/../../../mak-wt/dart_smb2-0.8.3}
IMG=$(grep -o 'ghcr.io/servercontainers/samba@sha256:[0-9a-f]*' "$PKG/test/integration/docker-compose.yml" | head -1)
[ -n "$IMG" ] || { echo "rig.sh: no Samba image in $PKG" >&2; exit 1; }
case $1 in
image) docker build -q -t $TC - < "$H/Dockerfile.tc";;
up) docker image inspect $TC >/dev/null 2>&1 || $0 image >/dev/null || exit 1
 docker volume create $N-share >/dev/null
 docker run -d --name $N-smb -e ACCOUNT_testuser=testpass -e UID_testuser=$(id -u) -e GROUPS_testuser=users \
  -e SAMBA_VOLUME_CONFIG_public="$(printf '[public]\npath = /shares/public\nvalid users = testuser\nwritable = yes\nread only = no\nguest ok = no\nforce user = testuser\nvfs objects =\n%s' "$SMB_EXTRA")" \
  -v $N-share:/shares/public $IMG >/dev/null
 docker exec $N-smb chmod 777 /shares/public
 [ -z "$SMB_CPU" ] || docker update --cpu-period 10000 --cpu-quota ${SMB_CPU}00 $N-smb >/dev/null || exit 1
 docker run -d --name $N-cli -v "$W":/src:ro debian:trixie-slim sh -c 'mkdir -p /w; for d in /src/*/bundle; do n=$(basename $(dirname $d)); mkdir -p /w/$n; cp -r $d /w/$n/; done; touch /w/.ready; exec sleep 1000000' >/dev/null
 # Docker Desktop's bridge has an MTU of 65535: the first ten packets of a cold connection would hold 640 KB, not 14.
 for r in smb cli; do docker run -d --name $N-tc-$r --network container:$N-$r --cap-add NET_ADMIN $TC >/dev/null
  docker exec $N-tc-$r ip link set dev eth0 mtu 1500 || { echo "rig.sh: no MTU of 1500 on $r" >&2; exit 1; }; done
 for i in $(seq 100); do docker exec $N-cli test -e /w/.ready 2>/dev/null && break; sleep .1; done
 $0 ip;;
ip) docker inspect -f '{{.NetworkSettings.Networks.bridge.IPAddress}}' $N-smb;;
down) docker rm -f $N-tc-smb $N-tc-cli $N-smb $N-cli >/dev/null; docker volume rm $N-share >/dev/null;;
clear) for r in smb cli; do docker exec $N-tc-$r tc qdisc del dev eth0 root 2>/dev/null; done;;
shape) D=$(echo $2 | awk '{print $1/2}'); L=${4:+loss $4%}
 # Docker Desktop's kernel has no high resolution timers: netem adds 1 to 2.5 ms to every round trip there.
 # Under 1 ms the link is the bare bridge (0.1-0.2 ms, no rate limit), which is nearer to what is asked.
 if [ "$(uname)" = Darwin ] && awk "BEGIN{exit !($2<1)}"; then $0 clear; for r in smb cli; do docker exec $N-tc-$r ethtool -K eth0 tso off gso off gro off >/dev/null; done; echo "rig.sh: $2 ms is the bare bridge on this kernel" >&2; exit 0; fi
 for r in smb cli; do docker exec $N-tc-$r ethtool -K eth0 tso off gso off gro off >/dev/null || echo "rig.sh: ethtool failed on $r" >&2
  docker exec $N-tc-$r tc qdisc replace dev eth0 root netem delay ${D}ms rate $3 limit ${QL:-20000} $L || echo "rig.sh: tc failed on $r" >&2; done;;
kill) [ "$(uname)" = Darwin ] && { echo 'rig.sh: kill needs a kernel with INET_DIAG_DESTROY, which Docker Desktop has not' >&2; exit 1; }
 docker exec $N-tc-smb ss -K state established sport = :445 >/dev/null;;
tap) docker run --rm --network container:$N-cli --cap-add NET_RAW -v "$H":/h:ro python:3.12-slim python3 /h/tap.py $2;;
run) shift; docker exec -i $(for v in $RIG_ENV; do printf -- "-e %s " "$v"; done) -w /w $N-cli "$@";;
esac
