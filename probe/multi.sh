#!/bin/bash
# multi.sh <tag> "<variants>" <pause ms> <rtt> <rate> <tests> [rounds]: multi.py on a rig of its own (QL: packets the queue of the link holds)
cd $(dirname $0); export RIG=smb83-$1; ./rig.sh up >/dev/null 2>&1; sleep 5; ./rig.sh shape $4 $5 $LOSS; export PERF_HOST=$(./rig.sh ip)
timeout ${T:-170} python3 multi.py "$2" $6 ${7:-3} $3 > out/$1.txt 2>&1; ./rig.sh down >/dev/null 2>&1; echo "== $1: pause $3, rtt $4 ms, $5, queue ${QL:-20000}, loss ${LOSS:-0}"; cat out/$1.txt
