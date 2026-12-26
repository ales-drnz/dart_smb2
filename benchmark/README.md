# Benchmarks

How long the calls of a pool take, and how fast it streams, against the
Samba container of the integration suites, through a relay that shapes the
link. Nothing here ships with the package (`/benchmark/` is in
`.pubignore`).

| file | what it is |
|---|---|
| `bench.dart` | the measurements, one JSON line each |
| `summarize.dart` | a markdown table of two builds from those lines |
| `run.sh` | two git refs compared on every profile, or the smoke check |
| `netem/Dockerfile`, `netem/relay.sh` | the shaped relay and its profiles |

Docker is needed, and the container of `test/integration/docker-compose.yml`,
which `run.sh` starts when it is not running.

## Running

Compare the latest tag with `HEAD` on the three profiles:

```sh
benchmark/run.sh compare
benchmark/run.sh compare v0.5.1 my-branch
```

Each ref is checked out with `git worktree add` into a temporary directory,
and the `bench.dart` and `summarize.dart` of the current checkout are copied
into it, so both builds run the same measurements. The worktrees and the
relay are removed on exit; the results stay in `.dart_tool/bench/<time>/`
(`results.jsonl` and `summary.md`), or in `$OUT`.

A ref that pins a libsmb2 release not published yet needs a local build of
it (libsmb2-scripts' `release_builds/`), given by directory:

```sh
DART_SMB2_LIBSMB2_DIR=../libsmb2-scripts/release_builds benchmark/run.sh compare
```

`DART_SMB2_LIBSMB2_DIR` is for new, `DART_SMB2_LIBSMB2_DIR_BASE` for base.
`run.sh` writes it as `hooks.user_defines` into the pubspec of the temporary
worktree only; the pubspec of the checkout is never changed.

A shorter run:

```sh
PROFILES=wifi ROUNDS=2 REPS=5 TESTS=small_read,list_small,seq_read \
  BENCH_ARGS='--big-mib 32' benchmark/run.sh compare
```

Other settings are listed at the top of `run.sh`: the relay's name, port
and image (`RELAY_NAME`, `RELAY_PORT`, `RELAY_IMAGE`, to keep clear of
another relay), and `SAMBA_HOST` when the server is not on 127.0.0.1:445.

`bench.dart` also runs alone, from the package root, against any server
with the integration account (`--help` lists the options):

```sh
dart run benchmark/bench.dart --seed-only
dart run benchmark/bench.dart --host 127.0.0.1:1445 --label wifi --rtt-ms 5 \
  --tests small_read,list_small --workers 1 --out results.jsonl
```

`--seed` writes what is missing of the data under `bench/` on the share: a
directory of 10 000 empty files, a tree of 100 directories of 100 files,
2 000 files of 4 KiB and a 256 MiB file. It takes a minute the first time.

## Profiles

Defined once, in `netem/relay.sh` (`relay.sh profiles`). The delay is
added each way, so the round trip is twice it:

| profile | delay each way | rate | round trip |
|---|---|---|---|
| lan | 0.25 ms | 1 Gbit/s | 0.5 ms |
| wifi | 2.5 ms | 300 Mbit/s | 5 ms |
| far | 10 ms | 100 Mbit/s | 20 ms |
| slow | 5 ms | 20 Mbit/s | 10 ms |
| wan | 10 ms | 1 Gbit/s | 20 ms |

`loopback` in `PROFILES` measures the server without the relay. `run.sh`
runs the first three unless `PROFILES` says otherwise: `slow` and `wan`
are the links where the read window of the pipelined workers shows (a
stat behind 1 MiB on `slow`, a stream held by it on `wan`), and the
others keep it out of the way.

## The read window

Pipelined workers share the bytes they keep in flight, sized by how long
an echo waits behind them (0.7.0 on); before, each had 1 MiB. `--window fixed` brings
back the 1 MiB of the releases before, `--window adaptive` asks for the
sized one, and each line records which. Compare them on one build, with
the same ref on both sides and the window of each in `BENCH_ARGS_BASE`
and `BENCH_ARGS_NEW`:

```sh
PROFILES='lan wifi far slow wan' REPS=5 TESTS=seq_read,stream_vs_stat \
  BENCH_ARGS='--pipelined' BENCH_ARGS_BASE='--window fixed' \
  BENCH_ARGS_NEW='--window adaptive' benchmark/run.sh compare HEAD HEAD
```

The option reaches an internal setting, so it fails on a release without
it.

## Tests

| test | measures | unit |
|---|---|---|
| `list_small` | `listDirectory` of 100 entries | ms per call |
| `list_flat` | `listDirectory` of 10 000 entries | ms |
| `tree` | `streamDirectory`, recursive, 10 100 entries | ms |
| `small_read` | `readFile` of 4 KiB | ms per call |
| `open_read` | `openFileWithSize`, one read, `closeHandle` | ms per call |
| `with_file` | `withFile` with two reads, the first 1024 bytes and the last 128 | ms per call |
| `range_read` | `readFileRange` past the end of 4 KiB | ms per call |
| `seq_read` | `streamFile` of `--big-mib` | MiB/s |
| `stream_vs_stat` | a stat and a listing every 20 ms during a stream | ms, MiB/s |
| `upload_vs_stat` | the same as `stream_vs_stat` during an upload in chunks of 4 MiB | ms, MiB/s |
| `play_vs_stat` | the same while a player reads 1 MiB every 250 ms | ms |
| `paced_stream` | the same while a stream is taken at 8 MiB/s | ms |
| `upload`, `download`, `copy` | `--big-mib` each way, and server side | MiB/s |
| `copy_tree` | `copyTree` of 200 files of 16 KiB | ms |
| `stream_start` | `streamFile` up to its first chunk | ms |
| `upload_small` | `uploadFile` of 60 new files of 20 KiB at once | ms |
| `rmdir_tree` | recursive `rmdir` of 20 directories of 10 files | ms |
| `cold` | what an app asks as it opens, each on a new pool: nothing, a `stat`, 8 of them, a listing and 12 files, 40 files, `tree`, the first piece of a stream | ms from before `connect` |

The first eight run by default; `--tests all` runs every one. Each timed
test makes one untimed call first. The per-call tests take `--reps` ×
`--calls` samples (10 × 20), the others `--reps`.

## Reading the results

Every line of `results.jsonl` is one measurement: `build`, `ref`, `label`
(the profile), `mode`, `workers`, `interactive`, `pipelined`, `test`,
`unit`, `better` (`lower` or `higher`), and of the samples `n`, `p50`,
`p95`, `p25`, `p75`, `iqr`, `min`, `max`. With `--rtt-ms` (which `run.sh`
passes from the profile) a time in ms also has `rt_per_call`, its p50 over
the round trip: about 1 for a call that is one request, 3 for open, read
and close one after the other. With `--local-host` a line also has
`local_p50`, the p50 of the same test on the server without the relay, and
`rt_net`, the round trips once that is taken off. `env` records the Dart version, the OS, the
CPU count and, on Linux, the load average at the time.

`summarize.dart` folds the rounds of a build into the median of their p50
and of their IQR, and puts new over base: below 1 is faster for times,
above 1 for rates. "beyond IQR" says whether the two medians are further
apart than the larger of the two IQRs; a difference within it is noise.

## Smoke check

```sh
benchmark/run.sh smoke
```

On the wifi profile with one worker, a 4 KiB `readFile` must take at most
1.5 round trips and a listing of 100 entries at most 1.5; the exit code is
1 above either. The same calls are timed first on the server without the
relay (`--local-host`), and that p50, the local work of the client and of
Samba, is taken off before the time is divided by the round trip
(`rt_net`). A loaded machine then moves the count little, where the bare
`rt_per_call` would grow with the load. It runs in the current
checkout, or in a worktree of a ref given after `smoke`, or when
`DART_SMB2_LIBSMB2_DIR` is set.

## Caveats

- Client, relay and server share one machine: they compete for its CPUs,
  and its load (`env.loadavg1`) moves the numbers. Compare runs of the same
  machine only, and an idle one.
- On loopback the times are mostly the client's and Samba's own work, and
  vary by tens of percent from run to run; the shaped profiles are steadier,
  and their round trips are what the client changes most.
- netem adds a fixed delay and a rate, with no loss, no jitter and no
  reordering: it is a clean link, kinder than a real Wi-Fi.
- `rt_per_call` includes the local work of the call, so on a short round
  trip, or a busy machine, it reads high; `rt_net` takes it off.
- `run.sh` alternates the builds, the other way round every other round, so
  a drift of the machine falls on both. More rounds narrow it further.
