# Migrating to 0.7.1

0.7.1 removes no API. Code that builds with 0.7.0 builds with 0.7.1
unchanged. Two things behave differently.

## libsmb2-r21

The hook bundles `libsmb2-r21`. A libsmb2 of your own that
`hooks.user_defines` points at must be a build of libsmb2-scripts at
`libsmb2-r21`: with any other release, connecting fails with an
`Smb2Exception` of type `notSupported` that names the release it found.

## A file gone while it is written

When the connection drops while a file is written, and someone else has
removed or renamed the file by the time the pool reconnects, `streamWrite`
and `writeToHandle` fail with `notFound`. They made the file again before,
without what had been written to it.

# Migrating to 0.7.0

0.7.0 removes no API. Code that builds with 0.6.1 builds with 0.7.0
unchanged. Five things behave differently.

## A fifth connection

A pool connected without `workers` and `interactiveWorkers` has five
workers, so five connections and a `workerCount` of 5, where it had four.
Four serve every call, and the fifth only the short ones (`stat`,
listings, `mkdir`, ...), which no longer wait when transfers keep the
others busy.

A pool given `workers` or `interactiveWorkers`, or a `pipelined` one, has
the connections it had. With `interactiveWorkers`, its short calls now
also go to the other workers while no transfer runs there.

`connect` fails when the server refuses one of the connections. To have
the four of before, for a server that limits them:

```dart
final pool = await Smb2Pool.connect(
  host: 'nas.local',
  share: 'Music',
  workers: 4,
);
```

A pool with a number of `workers` of your own keeps none for the short
calls unless you ask: `workers: 3, interactiveWorkers: 1`.

## Idle connections are checked

`idleCheck` is a minute by default, where it was off. A worker idle that
long sends an echo, and its next call waits one round trip for another;
when the line is dead it is replaced after about 5 seconds instead of the
30 of the default `timeout`. `idleCheck: Duration.zero` turns it off.

An app that knows when it goes to the background can stop the echoes
there with `pauseChecks`, and check every connection as it comes back
with `checkConnections`.

## Small uploads go straight to their path

`uploadFile` of a new file of up to 1 MiB creates it at its path in one
request, where it wrote a temporary file and renamed it. Nobody can open
the file before it is whole, and it is never left half written, but a
listing may show it with a size of 0 for an instant. A larger file, and
one that replaces another, still goes through the temporary file.

A `cancelToken` cancelled while that request is on its way waits for its
end, 5 seconds at most: the upload succeeds when the file arrived.

## libsmb2-r20

The hook bundles `libsmb2-r20`. A libsmb2 of your own that
`hooks.user_defines` points at must be a build of libsmb2-scripts at
`libsmb2-r20`: with any other release, connecting fails with an
`Smb2Exception` of type `notSupported` that names the release it found.

## With pipelined

`pipelined` stays experimental and off by default. Its workers now keep
listings, opens, closes, small whole-file reads and handle writes in
flight too, so calls you do not await may end in another order than you
made them, as they may across workers. Await a call before one that
depends on it. The calls on one handle keep their order.

# Migrating to 0.6.0

0.6.0 adds HarmonyOS, Tizen and tvOS and removes no API. Code that
builds with 0.5.3 builds with 0.6.0 unchanged.

## libsmb2-r18

The hook bundles `libsmb2-r18`. A libsmb2 of your own that
`hooks.user_defines` points at must be a build of libsmb2-scripts at
`libsmb2-r18`: with `libsmb2-r17`, as with any other release, connecting
fails with an `Smb2Exception` of type `notSupported` that names the
release it found.

## 32-bit arm Linux

A build for 32-bit arm Linux now bundles the Tizen library, since
flutter-tizen builds for linux too; with 0.5.3 it stopped with an
`UnsupportedError`. A command-line tool for a Linux other than Tizen, such
as Raspberry Pi OS on 32 bits, sets the user define `tizen: false` to get
that error again, as no libsmb2 is built for it.

## fromErrno on tvOS

`Smb2ErrorType.fromErrno(errno, os: 'tvos')` reads the errno as Apple's,
as on iOS and macOS, where it read Linux's numbers before.

# Migrating to 0.5.3

0.5.3 removes no API. Code that builds with 0.5.2 builds with 0.5.3
unchanged. Six things behave differently.

## libsmb2-r17

The hook bundles `libsmb2-r17`. A libsmb2 of your own that
`hooks.user_defines` points at must be a build of libsmb2-scripts at
`libsmb2-r17`: with `libsmb2-r16`, as with any other release, connecting
fails with an `Smb2Exception` of type `notSupported` that names the
release it found.

## Logons on SMB 3.1.1

On SMB 3.1.1 the last reply of a logon must be signed, unless the server
says the session is guest or anonymous: that signature is what proves
nobody altered the negotiation. Samba and Windows sign it, as the
protocol requires. A server that does not now fails `connect` with an
`Smb2Exception` of type `accessDenied`.

## Guest logons

A logon with a user and a password that the server turns into a guest
one, as Samba's `map to guest = Bad User` does for an unknown user, now
fails `connect` with an `Smb2Exception` of type `accessDenied`, as
current Windows refuses it. Nothing signs the reply that says guest, so one on
the path could forge it and turn signing and encryption off. To reach a
share that allows guests, connect without a user:

```dart
client.connect(host: 'nas.local', share: 'public');
```

## Watch errors

A watch that fails reports the server's NT status and the matching
type, where it reported `unknown` with a status libsmb2 made up. A
watch the server refuses fails with `notSupported`; a handle or session
the server dropped, or a connection that ends, is `connection`, and the
watch of `Smb2Pool` reconnects after it instead of ending its stream.
Code that matched `unknown` for these needs the new types.

## A watched directory

A watch, like a listing, now opens its directory sharing delete. Another
client can rename or delete the watched directory, where with 0.5.2 both
failed with `inUse`. A renamed directory stays watched, and its events
keep the old path; a deleted one ends the watch with `notFound`.

## deleteFile on a directory

`deleteFile` on a directory fails with errno `EISDIR`, not `EPERM`, and
its type is still `isADirectory`.

# Migrating to 0.5.2

0.5.2 adds `pipelined` to `Smb2Pool.connect` and removes no API. Code
that builds with 0.5.1 builds with 0.5.2 unchanged.

## libsmb2-r16

The hook bundles `libsmb2-r16`. A libsmb2 of your own that
`hooks.user_defines` points at must be a build of libsmb2-scripts at
`libsmb2-r16`: with `libsmb2-r15`, as with any other release, connecting
fails with an `Smb2Exception` of type `notSupported` that names the
release it found.

# Migrating to 0.5.1

0.5.1 adds `interactiveWorkers` to `Smb2Pool.connect` and removes no API.
Code that builds with 0.5.0 builds with 0.5.1 unchanged. Two things
behave differently.

## libsmb2-r15

The hook bundles `libsmb2-r15`. A libsmb2 of your own that
`hooks.user_defines` points at must be a build of libsmb2-scripts at
`libsmb2-r15`: with `libsmb2-r14`, as with any other release, connecting
fails with an `Smb2Exception` of type `notSupported` that names the
release it found.

## readFileRange past the end

`readFileRange` with a range that runs past the end of the file returns
what is left of the file. A `length` too large to allocate used to fail
with `invalidParam`; it now reads to the end instead.

# Migrating to 0.5.0

0.5.0 moves to libsmb2 7.0.0; it adds no API and removes none. Code that
builds with 0.4.1 builds with 0.5.0 unchanged.

## libsmb2-r14

The hook bundles `libsmb2-r14`. A libsmb2 of your own that
`hooks.user_defines` points at must be a build of libsmb2-scripts at
`libsmb2-r14`: with `libsmb2-r13`, as with any other release, connecting
fails with an `Smb2Exception` of type `notSupported` that names the
release it found.

# Migrating to 0.4.0

0.4.0 fixes and hardens; it adds no API and removes none. Code that
builds with 0.3.0 builds with 0.4.0 unchanged. Three things behave
differently.

## libsmb2-r12

The hook bundles `libsmb2-r12`. A libsmb2 of your own that
`hooks.user_defines` points at must be a build of libsmb2-scripts at
`libsmb2-r12`: with `libsmb2-r11`, as with any other release, connecting
fails with an `Smb2Exception` of type `notSupported` that names the
release it found. An offline build points `hooks.user_defines` at a copy
of the `libsmb2-r12` release, or at libsmb2-scripts' `release_builds/`
built at `libsmb2-r12`, with the entry shown under 0.2.0 below.

## readFileChunked and a file that shrinks

`Smb2Client.readFileChunked()` throws an `Smb2Exception` of type `io`
when the file gets shorter while it is read, as `Smb2Pool.streamFile()`
does. It used to end the iteration early, so the caller had part of the
file and no error.

| 0.3.0 | 0.4.0 |
| --- | --- |
| The iteration ends before the size the file had when opened | An `Smb2Exception` of type `io` |

## A client that has watched

Once `Smb2Client.watch()` has been called, only `disconnect()` frees the
client's connection. Call it before the isolate ends:

```dart
final client = Smb2Client()..connect(host: host, share: share);
try {
  final watcher = client.watch('Inbox');
  // ...
} finally {
  client.disconnect();
}
```

In 0.3.0 an isolate that ended, or was killed, with a watching client
aborted the app. In 0.4.0 it does not, and the connection stays open
until the process ends. `Smb2Pool.watch()` needs no change.

# Migrating to 0.3.0

0.3.0 removes what 0.2.0 deprecated. Code that builds with 0.2.x
without deprecation warnings builds with 0.3.0 unchanged, except for
`streamWrite`'s return type (below).

## Removed names

| 0.2.x (deprecated) | 0.3.0 |
| --- | --- |
| `Smb2Client.open()` | `Smb2Client()` |
| `handle.isValid` | `!handle.isClosed` |
| `client.openFileHandle(path)`, `openFileHandleWrite(path)` | `client.openFile(path)`, `openFileWrite(path)` |
| `client.readHandle(...)`, `writeHandle(...)` | `client.readFromHandle(...)`, `writeToHandle(...)` |
| `client.fsync(h)`, `ftruncate(h, n)` | `client.fsyncHandle(h)`, `ftruncateHandle(h, n)` |
| `timeoutSeconds: 10` | `timeout: const Duration(seconds: 10)` |
| `pool.listShares(host: ...)` | `Smb2Pool.listSharesOn(host: ...)` |
| `isCanceled: () => stopped` | `cancelToken: token`, then `token.cancel()` |
| `poolHandle.closed` | `poolHandle.isClosed` |
| `poolHandle.refreshFinalizer()` | nothing: remove the call |
| `e.isConnectionError`, `type.isConnectionError` | `e.isNetworkFailure`, `type.isNetworkFailure` |
| `e.errorCode` | `e.errno` |
| `Smb2ErrorType.fileNotFound` | `Smb2ErrorType.notFound` |
| `Smb2ErrorType.classify(message, errno)` | `Smb2ErrorType.fromFailure(message: message, errno: errno)` |

`timeoutSeconds` went from `Smb2Pool.connect`, `Smb2Pool.listSharesOn`,
`Smb2Client.connect` and `Smb2Client.listShares`. A token, unlike
`isCanceled`, also stops a read in progress.

## streamWrite returns the bytes written

`Smb2Pool.streamWrite()` returns a `Future<int>`, the bytes written,
instead of a `Future<void>`. Awaiting it needs no change; code that passes
it where a `Future<void> Function()` is expected, such as a tear-off,
does.

## The path of a local failure

When `downloadToFile()` cannot write the local file, or `uploadFile()`
cannot read it, `Smb2Exception.path` is that local path, not the remote
one.

## libsmb2-r11

The hook bundles `libsmb2-r11`, whose libraries carry OpenSSL's libcrypto
for AES-GCM encryption: they are five to thirteen times larger (1.3 to
3.5 MB per architecture). An app that shows its licences adds OpenSSL's
Apache-2.0 text, `LICENSE-OpenSSL.txt` of the release, beside libsmb2's
(see NOTICE).

A libsmb2 of your own that `hooks.user_defines` points at must be a build
of libsmb2-scripts at `libsmb2-r11`. Before its first connection, each
isolate asks the library for its release (`smb2_scripts_release()`, which
only libsmb2-scripts patches in): with a libsmb2 of any other release, or
a build of upstream libsmb2, `connect`, `listShares` and every pool call
that connects fail with an `Smb2Exception` of type `notSupported` that
names the release it found:

| 0.2.x | 0.3.0 |
| --- | --- |
| A libsmb2 of another release, or upstream libsmb2, loaded and failed later, or read stat fields wrong | Connecting fails with an `Smb2Exception` of type `notSupported` |

Offline builds still work: point `hooks.user_defines` at a copy of the
`libsmb2-r11` release, or at libsmb2-scripts' `release_builds/` built at
`libsmb2-r11`.

## New in 0.3.0

Nothing here needs a change, but it may replace code of your own:

- a delete before a rename onto an existing file: `rename(from, to,
  overwrite: true)` replaces it in one request, with no moment without
  the file;
- your own `mkdir -p` or recursive delete: `mkdir(path, recursive: true)`
  and `rmdir(path, recursive: true)`. `rmdir` refuses the share root with
  an `ArgumentError`, stops at the first entry it cannot remove, and fails
  with `notSupported` before removing anything when the tree holds a link
  to a directory that Samba follows;
- a recursive listing: `streamDirectory(path, recursive: true)`;
- copies through `streamFile` and `streamWrite`: `copy` and `copyTree`;
- uploads through `streamWrite`: `uploadFile`, atomic and with progress;
- polling a directory for changes: `watch`, a stream of changes.

# Migrating to 0.2.0

0.2.0 bundles libsmb2 through a build hook instead of a Flutter plugin,
rebuilds the error model on the server's NT status, and adds cancel
tokens and atomic downloads. Most apps need the first three sections.

## libsmb2 comes from a build hook

dart_smb2 is a plain Dart package. The Gradle task, the podspecs, the
SwiftPM manifests and the CMake files are gone: a Dart build hook
downloads the binary for each target, checks its SHA-256 and bundles it.

- The package needs Dart 3.10, and Flutter 3.47 in a Flutter app.
- An Android app needs `minSdk` 24, which the binaries are built for: the
  hook fails the build below it.
- The first build of each target needs network access, and so does the
  first build after `flutter clean`, which removes the download.
- The bundled files are `libdart_smb2.so` (Android, Linux),
  `dart_smb2.dll` (Windows) and `libdart_smb2.framework` (iOS, macOS).
  Scripts that looked for `libsmb2.so` or `libsmb2.framework` in the app
  bundle need the new names.
- After upgrading, run `flutter pub get`: the generated plugin registrants
  drop dart_smb2, and `pod install` removes its pod.

To build offline or with a libsmb2 of your own, point the hook at local
files in the app's `pubspec.yaml`:

```yaml
hooks:
  user_defines:
    dart_smb2:
      libsmb2: path/to/libsmb2
```

This replaces libsmb2-scripts' `lib-local` / `lib-remote` switch.

## Errors

`Smb2Exception` takes named arguments, and its type now comes from the
NT status the server answered with, so it reads the same on every
platform (Windows errors were misclassified before).

| 0.1.x | 0.2.0 |
| --- | --- |
| `Smb2Exception(message, errno, type)` | `Smb2Exception(message, type: type, errno: errno)` |
| `e.errorCode` | `e.errno`, and `e.ntStatus` for the server's status |
| `e.isConnectionError` | `e.isNetworkFailure`, or `e.isTransient` to include a file in use |
| `Smb2ErrorType.fileNotFound` | `Smb2ErrorType.notFound`, or `e.isNotFound` |
| `e.type == Smb2ErrorType.auth` | `e.isAuthError` |
| `Smb2ErrorType.classify(message, errno)` | `Smb2ErrorType.fromFailure(message: message, errno: errno)` |

The old names still work and are deprecated, except the positional
constructor of `Smb2Exception`. `Smb2ErrorType.fromErrno(errno)` keeps
working and now reads the errno as the running platform numbers it (pass
`os:` for another one).

`Smb2ErrorType.fileNotFound` is an alias of `notFound`, not a value of its
own: `type.name` is `notFound`, and `Smb2ErrorType.values` does not list
it. The values, their order and `toString()` changed, so do not persist an
error type by index or by name across versions. `Smb2ErrorType` has new
values, so an exhaustive `switch` needs cases (or a default) for
`notEmpty`, `isADirectory`, `inUse`, `notSupported`, `state` and
`cancelled`.

`errno` (and `errorCode`) is the errno of the failed call, or, for an open
or a listing, which return none, the errno of the server's status. It is
null for a transport failure, where 0.1.x read whatever status an earlier
call had left. Check `isNetworkFailure` or `isNotFound` rather than errno
values.

Some failures change type:

- a closed pool, a closed handle and a client that is not connected
  report `state`, not `unknown`;
- `Smb2Pool.connect()` with wrong credentials reports `auth`, not
  `unknown` (the worker's own error, not "Worker failed to start");
- `Smb2Pool.connect()` and `Smb2Client.connect()` with a user the server
  does not know report `auth`, or `accessDenied` from a server that maps
  unknown users to guest and refuses the guest at the tree connect (the
  same answer as for a known user without access to the share);
- a host name that does not resolve reports `connection`, not `io`;
- `truncate` of a directory reports `isADirectory`; it used to return
  without doing anything;
- `rmdir` of a directory with entries reports `notEmpty`, and `rmdir` of a
  file `notADirectory`; they used to return without removing the
  directory, and to delete the file;
- `deleteFile` of a directory, or of a link to one, reports `isADirectory`;
  it used to delete an empty one and to return without doing anything on
  one with entries. Remove a link to a directory with `rmdir`;
- a server out of resources (too many open files, no memory) reports
  `inUse`, which `isTransient` covers, and a read-only share
  `accessDenied`;
- a stopped stream or download reports `cancelled`;
- `Smb2Pool.connect(workers: 0)` throws `invalidParam`; it used to make a
  pool without workers.

## Downloads and cancellation

`downloadToFile()` takes the destination as a path and writes it
atomically: a temporary file next to it, renamed once complete and
removed on failure. Drop your own `.part` and rename logic.

| 0.1.x | 0.2.0 |
| --- | --- |
| `pool.downloadToFile(path, File(dest))` | `pool.downloadToFile(path, dest)` |
| `isCanceled: () => stopped` | `cancelToken: token`, then `token.cancel()` |
| catching `Smb2Exception('Read canceled')` | `on Smb2Exception catch (e) { if (e.isCancelled) ... }` |

`isCanceled` still works on `streamFile` and `downloadToFile`, and is
deprecated: it is asked before each chunk, as before, but it cannot stop a
read in progress, which a token does.

```dart
final token = Smb2CancelToken();
final download = pool.downloadToFile(remotePath, localPath, cancelToken: token);
// The user pressed stop:
token.cancel();
```

Every call on a connected pool takes a `cancelToken`, except
`closeHandle`, `disconnect` and the deprecated `listShares`, so a page can cancel its listings and
reads the same way it cancels dart_plex and dart_jellyfin calls.

## Calls that are not repeated

After a network failure the pool reconnects the worker and repeats the
call, as before, except for `mkdir`, `rmdir`, `deleteFile` and `rename`:
the server may have done them before the connection dropped. Their
network failure now reaches you; check the outcome (`exists`) or call
again if that suits your app.

## Timeouts

`timeout: Duration` replaces `timeoutSeconds: int` on `connect`,
`listSharesOn`, `Smb2Client.connect` and `Smb2Client.listShares`. The old
argument still works and is deprecated.

```dart
final pool = await Smb2Pool.connect(
  host: host,
  share: share,
  timeout: const Duration(seconds: 10),
);
```

## The synchronous client

`Smb2Client`'s method names now match the pool's. The old ones still work
and are deprecated.

| 0.1.x | 0.2.0 |
| --- | --- |
| `Smb2Client.open()` | `Smb2Client()` |
| `client.listShares(host: ...)` | `Smb2Client.listShares(host: ...)`, static |
| `openFileHandle`, `openFileHandleWrite` | `openFile`, `openFileWrite` |
| `readHandle`, `writeHandle` | `readFromHandle`, `writeToHandle` |
| `fsync`, `ftruncate` | `fsyncHandle`, `ftruncateHandle` |
| `handle.isValid` | `!handle.isClosed` |

`readFileRange()` and `readFromHandle()` return the whole range asked for
(fewer bytes only at the end of the file); they used to stop at the
server's MaxReadSize. A closed handle can be closed again; any other use
throws a `state` error instead of reaching freed memory.

## Types

- `Smb2Stat` has `accessed`, `changed` and `attributes` (`isHidden`), and
  its times keep their microseconds. Code that builds an `Smb2Stat`
  passes `accessed` and `changed`.
- `Smb2ShareInfo` has `remark`.
- The public classes are `final`: wrap them instead of extending or
  implementing them.
- `Smb2PoolHandle` no longer exposes `worker`, `id` or `markClosed()`; it
  has `path`, `writable` and `isClosed`. `closed` (now read-only) and
  `refreshFinalizer()` (which does nothing now) still work and are
  deprecated.
- `Smb2File` is made by `Smb2Pool.withFile`; its constructor is internal.
