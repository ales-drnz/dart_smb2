#!/bin/sh
# Runs the benchmarks of benchmark/bench.dart through the shaped relay of
# benchmark/netem, against the Samba container of the integration suites.
#
#   benchmark/run.sh compare [<base ref> [<new ref>]]
#       base (default: the latest tag reachable from HEAD) against new
#       (default: HEAD), each in a git worktree of its own in a temporary
#       directory, alternated over $ROUNDS rounds on every profile of
#       $PROFILES; then the table of benchmark/summarize.dart.
#   benchmark/run.sh smoke [<ref>]
#       the round trips of a 4 KiB readFile and of a small listing on the
#       wifi profile, one worker, less the same calls' time on the server
#       without the relay; exits 1 above the limits. Runs in this
#       checkout, or in a worktree of <ref> when a ref or a local libsmb2 is
#       given.
#
# The bench files of this checkout run against every ref. The checkout's
# own files, pubspec.yaml included, are never changed: a ref that needs a
# local libsmb2 (a release not published yet) gets it in its worktree's
# pubspec.yaml only, from
#
#   DART_SMB2_LIBSMB2_DIR       the libsmb2 of new (and of smoke)
#   DART_SMB2_LIBSMB2_DIR_BASE  the libsmb2 of base
#
# Other settings: PROFILES (lan wifi far; loopback is the server without
# the relay), ROUNDS (2), REPS (10), TESTS (bench.dart's default), BENCH_ARGS
# (more bench.dart options), BENCH_ARGS_BASE and BENCH_ARGS_NEW (more of
# them for one build only: two settings of one ref against each other),
# OUT (the results directory, by default under
# .dart_tool/bench/), SAMBA_HOST (127.0.0.1, the server without the relay,
# used to seed), and RELAY_NAME, RELAY_PORT, RELAY_IMAGE, BENCH_NETWORK of
# netem/relay.sh.
set -eu
repo=$(cd "$(dirname "$0")/.." && pwd)
bench=$repo/benchmark
relay=$bench/netem/relay.sh
PROFILES=${PROFILES:-lan wifi far}
ROUNDS=${ROUNDS:-2}
REPS=${REPS:-10}
TESTS=${TESTS:-}
BENCH_ARGS=${BENCH_ARGS:-}
BENCH_ARGS_BASE=${BENCH_ARGS_BASE:-}
BENCH_ARGS_NEW=${BENCH_ARGS_NEW:-}
SAMBA_HOST=${SAMBA_HOST:-127.0.0.1${SMB2_HOST_PORT:+:$SMB2_HOST_PORT}}
SAMBA_CONTAINER=${SAMBA_CONTAINER:-dart-smb2-test}
RELAY_PORT=${RELAY_PORT:-1445}
export RELAY_PORT
work=$(mktemp -d)
relay_up=

cleanup() {
  [ -z "$relay_up" ] || "$relay" down
  for dir in "$work"/base "$work"/new; do
    [ ! -d "$dir" ] || git -C "$repo" worktree remove --force "$dir" || true
  done
  rm -rf "$work"
  git -C "$repo" worktree prune
}
trap cleanup EXIT
trap 'exit 130' INT TERM

ensure_samba() {
  running=$(docker inspect -f '{{.State.Running}}' "$SAMBA_CONTAINER" \
    2>/dev/null || true)
  [ "$running" = true ] && return
  echo "Starting $SAMBA_CONTAINER" >&2
  (
    cd "$repo/test/integration"
    env=.env.test
    [ -f "$env" ] || env=.env.test.example
    mkdir -p volumes/share
    SMB2_UID=$(id -u) docker compose --env-file "$env" up -d --wait
  )
}

# prepare <build> <ref> [<libsmb2 dir>]: a worktree of <ref> at
# $work/<build>, with this checkout's bench files, resolved and compiled.
prepare() {
  dir=$work/$1
  git -C "$repo" worktree add -q --detach "$dir" "$2"
  mkdir -p "$dir/benchmark"
  cp "$bench/bench.dart" "$bench/summarize.dart" "$dir/benchmark/"
  if [ -n "${3:-}" ]; then
    if grep -q '^hooks:' "$dir/pubspec.yaml"; then
      echo "run.sh: $2 has hooks: in its pubspec.yaml already" >&2
      exit 1
    fi
    lib=$(cd "$3" && pwd)
    printf '\nhooks:\n  user_defines:\n    dart_smb2:\n      libsmb2: %s\n' \
      "$lib" >>"$dir/pubspec.yaml"
  fi
  (
    cd "$dir"
    dart pub get >/dev/null
    # The build hook and the compile, outside of the timed runs.
    dart run benchmark/bench.dart --help >/dev/null
  )
}

describe() { # ref: the ref and its commit
  echo "$1@$(git -C "$repo" rev-parse --short "$1^{commit}")"
}

seed() { # dir
  (cd "$1" && dart run benchmark/bench.dart --host "$SAMBA_HOST" \
    --workers 4 --seed-only)
}

start_relay() {
  "$relay" build
  "$relay" up
  relay_up=1
  sleep 2
}

compare() {
  base=${1:-$(git -C "$repo" describe --tags --abbrev=0 HEAD)}
  new=${2:-HEAD}
  out=${OUT:-$repo/.dart_tool/bench/$(date +%Y%m%d-%H%M%S)}
  mkdir -p "$out"
  results=$out/results.jsonl
  ensure_samba
  prepare base "$base" "${DART_SMB2_LIBSMB2_DIR_BASE:-}"
  prepare new "$new" "${DART_SMB2_LIBSMB2_DIR:-}"
  base_ref=$(describe "$base")
  new_ref=$(describe "$new")
  seed "$work/new"
  start_relay
  for profile in $PROFILES; do
    if [ "$profile" = loopback ]; then
      host=$SAMBA_HOST rtt=
    else
      "$relay" shape "$profile"
      host=127.0.0.1:$RELAY_PORT rtt=$("$relay" rtt "$profile")
    fi
    round=1
    while [ "$round" -le "$ROUNDS" ]; do
      # Alternated, and the other way round every other round.
      order='base new'
      [ $((round % 2)) -eq 1 ] || order='new base'
      for build in $order; do
        if [ "$build" = base ]; then
          ref=$base_ref own=$BENCH_ARGS_BASE
        else
          ref=$new_ref own=$BENCH_ARGS_NEW
        fi
        # shellcheck disable=SC2086 # BENCH_ARGS is a list of options
        (cd "$work/$build" && dart run benchmark/bench.dart --build "$build" \
          --ref "$ref" --label "$profile" --host "$host" \
          ${rtt:+--rtt-ms "$rtt"} --reps "$REPS" ${TESTS:+--tests "$TESTS"} \
          --out "$results" $BENCH_ARGS $own)
      done
      round=$((round + 1))
    done
  done
  "$relay" clear
  (cd "$work/new" && dart run benchmark/summarize.dart "$results") \
    | tee "$out/summary.md"
  echo "Results in $out" >&2
}

smoke() {
  ensure_samba
  if [ -n "${1:-}" ] || [ -n "${DART_SMB2_LIBSMB2_DIR:-}" ]; then
    prepare new "${1:-HEAD}" "${DART_SMB2_LIBSMB2_DIR:-}"
    dir=$work/new
  else
    dir=$repo
  fi
  seed "$dir"
  start_relay
  "$relay" shape wifi
  (cd "$dir" && dart run benchmark/bench.dart --smoke --workers 1 \
    --label wifi --build smoke --host "127.0.0.1:$RELAY_PORT" \
    --local-host "$SAMBA_HOST" \
    --rtt-ms "$("$relay" rtt wifi)" --reps "${REPS:-10}")
}

case ${1:-} in
  compare) shift; compare "$@" ;;
  smoke) shift; smoke "$@" ;;
  *) sed -n '2,30p' "$0" >&2; exit 64 ;;
esac
