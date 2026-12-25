# dart_smb2 integration tests

The suites in this folder run the `Smb2Client` and `Smb2Pool` API against a real Samba 4 server in Docker, and in CI against ksmbd and Windows Server too. A plain `dart test` skips them; CI runs them on pushes to `main` and `release/**` and on pull requests.

## Running them

```bash
# From the dart_smb2 repo root: start the container and seed the share.
dart run test/integration/bootstrap.dart

# Run every suite, one file at a time (the dart_test.yaml preset).
dart test -P integration

# Only the integration suites.
dart test -P integration test/integration
```

The bootstrap starts the container with `docker compose up --wait`, gives its `testuser` your uid so it can write to the share folder, and writes a 1 MiB seed file (`dart_smb2_seed.bin`). Running it again leaves a running container and a present seed alone. Each suite works in a scratch folder of its own on the share (`zz_<suite>_<random>`) and removes it at the end; the bootstrap removes the ones an interrupted run left behind, once they are ten minutes old.

`pool_checks_test.dart`, `pool_hang_test.dart`, `pool_cancel_test.dart` and `pool_reconnect_test.dart` put a TCP proxy of their own (`TcpProxy` in `_fixture.dart`) between the pool and the server, to cut, freeze and refuse connections.

The library comes from the build hook as in any app: the pinned release, or the binaries `hooks.user_defines` points at.

## Another server

The suites also run against a server that is not the container, on the machine that runs the tests. The environment names it, and wins over `.env.test`:

| Variable | Value |
|---|---|
| `SMB2_SERVER` | `ksmbd` or `windows` (`samba` when unset) |
| `SMB2_HOST`, `SMB2_HOST_PORT` | its address and port (`127.0.0.1` and `445` when unset) |
| `SMB2_SHARE`, `SMB2_USER`, `SMB2_PASS` | the share and the account |
| `SMB2_SHARE_DIR` | the local directory it shares, where some tests make files without SMB |

The share holds `dart_smb2_seed.bin`, 1 MiB of zeros. `.github/scripts/smb_server_ksmbd.sh` and `.github/scripts/smb_server_windows.ps1` set such a server up on a CI runner. They change system settings: do not run them on your own machine.

```bash
dart test -P other-server test/integration
SMB2_TEST_PIPELINED=1 dart test -P pipelined,other-server test/integration
```

The preset leaves out the tests with the tag `samba-only`, which look into the container or restart it. A test that a server cannot run for another reason is skipped there and says why.

## On the device

These suites run on the host. `test_app/` holds the on-device ones: a
Flutter app that bundles libsmb2 through the hook and runs
`integration_test/smoke_test.dart` on Android, iOS, Linux, macOS and
Windows, offline and, with `--dart-define=SMB2_TEST_HOST=...`, against
this container. See `test_app/README.md`.

## Settings

The container and the tests read `test/integration/.env.test`, or `.env.test.example` when there is none:

```env
SMB2_HOST_PORT=445
SMB2_SHARE=public
SMB2_USER=testuser
SMB2_PASS=testpass
```

`SMB2_TEST_PIPELINED=1` in the environment connects every pool of the suites with `pipelined: true`. Tests that would do the same in both modes have the tag `any-mode`, and the preset `-P pipelined` leaves them out of that run. `SMB2_CONTAINER` names the Samba container the tests `docker exec` into, when it is not `dart-smb2-test`.

The container binds `127.0.0.1` only. If port 445 is taken (macOS File Sharing, another SMB server), set another `SMB2_HOST_PORT` in `.env.test`: the tests connect to `127.0.0.1:<port>`.

## Teardown

```bash
cd test/integration
docker compose --env-file .env.test.example down   # stop, keep the share's files
rm -rf volumes                                     # the share's files (a bind mount)
```

Nothing in `test/` ships to pub.dev.
