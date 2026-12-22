## [0.7.0] - 22-12-2026

### libsmb2-r20
**All platforms**
- Built from upstream master e6b47fe: the logon takes its time from the server's challenge, so a server whose clock is off no longer refuses it.
- The connections have TCP keepalive: a server gone without closing them is found in about 90 seconds, also while nothing is sent.
- A sync call whose wait fails closes the connection, so the next call never reads the rest of its reply, and a call that already finished keeps its result.
- An interrupted call closes every handle it opened and frees its replies, and a new connection takes over none of them.
- `smb2_disconnect_share` waits for its reply instead of returning at once.
- `rename` and `link` act on a symbolic link itself. On Samba, renaming a link made on the server used to rename the file it points to and leave the link broken; it now fails with `notFound` and changes nothing. A link made with `symlink` is still not to be renamed on Samba, see `doc/files.md`.
- A notification that a server breaks an oplock or a lease no longer closes a signed or encrypted connection.
- `smb2_batch` keeps many removals, new directories or copies on the server in flight on one connection.
- A connection can close the session of the one that dropped before it, with the files it had open.

### Windows
**Fixed**
- `smb2_get_fd` and `smb2_set_interrupt_fd` are bound with a socket's real width on 64-bit Windows.

### All platforms
**Breaking**
- `Smb2Pool.connect` without `workers` and `interactiveWorkers` opens five connections instead of four: four workers, and one kept for the short calls. With either of them given, or with `pipelined`, the pool has the workers it had. See MIGRATION.md.
- `idleCheck` is a minute by default instead of off: a worker idle that long sends an echo, and its next call one before it. `Duration.zero` turns it off.
- A libsmb2 of your own, set through `hooks.user_defines`, must be a build of libsmb2-scripts at `libsmb2-r20`.

**Added**
- `Smb2Pool.checkConnections` checks the idle connections now, reconnects the lost ones, and tells whether every worker has a connection: for an app back in the foreground, or a device that changed network.
- `Smb2Pool.pauseChecks` stops the echoes on a timer and the retries in the background until the next `checkConnections`, for an app that goes to the background.

**Changed**
- `uploadFile` of a new file of up to 1 MiB takes one round trip instead of four, and two instead of four when it replaces one. The new file goes straight to its path: nobody can open it before it is whole, but a listing may show it empty for an instant. Cancelled while it is sent, the call waits up to 5 seconds and succeeds when the file arrived.
- A cancelled `writeFile` or `writeFileRange` stops before its next request, instead of leaving the one in flight behind on a worker already serving other calls.
- `downloadToFile`, and a `copy` that goes through this machine, open the file with its first part: a file of up to 960 KiB takes one round trip instead of three. `onProgress` gets that part first.
- `copyTree` and `rmdir(recursive: true)` keep up to 64 small files or directories in flight on each worker, instead of one: 200 small files over a 20 ms link are copied in a third of a second, not in seven.
- A worker that reconnects has the server close its lost session at once: files it had open are no longer in use until the server notices.
- With streams or downloads on every other worker, a `stat` or a listing on the interactive worker of a default pool no longer waits for their chunks.
- With `interactiveWorkers`, the short calls also go to the other workers while no transfer runs there, so many at once are not left to one worker.
- With `interactiveWorkers`, the rename that ends an upload or a copy goes to the workers of the transfers: many small uploads at once no longer end one after the other on the interactive one.
- An idle line that leaves the pool's echo unanswered is closed at once, without the logoff that took up to 5 seconds more.
- `closeHandle` after a long idle checks the line first, as the other calls do, and ends when it is dead, instead of waiting out the timeout.

**Changed, with `pipelined` (experimental)**
- Listings, opens for reading, closes, `readFile` and `readFileRange` of what one request carries, and the writes through handles, uploads included, are in flight together as the reads, stats and echoes were: a `stat` no longer waits for a chunk of an upload, and a tree walk lists four directories ahead on each worker.
- The workers share the bytes in flight, sized by how long an echo waits behind them, instead of 1 MiB each: with four streams, a `stat` waits 11 ms instead of 116 on a Wi-Fi link and 33 instead of 240 on one of 100 Mbit and 20 ms, for up to 1.5% of the throughput.
- An upload keeps its next chunk queued on a pool of one worker too.
- Calls you do not await may end in another order than you made them. Those on one handle keep it.

**Fixed**
- A write repeated after a dropped connection, or sent after the check of an idle one, carries the bytes it was given, not what the caller put in the buffer meanwhile.
- A handle call that waits for the check of an idle line is sent before a `closeHandle` made after it, instead of failing, and calls on one handle keep their order there, with a `cancelToken` or without.
- Calls made before `disconnect` that wait for the check of an idle line are sent, as the others are, instead of failing with `state`.
- The calls made together after a long idle are spread over the workers, instead of all going to the first ones checked.
- On a `pipelined` worker, a call made after another had lost the connection fails and reconnects at once, instead of waiting out the timeout, or for ever with none.
- Handles left open on a line that died no longer add up their timeouts: neither before the next call or `checkConnections`, nor in a worker that outlived `disconnect`.
- A write or another change of a path made after a cancelled one waits until the server is done with the older one, instead of being overwritten by it now and then.
- A cancelled `uploadFile` or `copy` no longer leaves its temporary file when the server opens it after its removal, and a `disconnect` leaves them the time to remove it.
- Calls on one handle keep their order when the line drops or a call times out: a write repeated after the reconnect no longer lands over a later one.
- An upload or a copy that fails because the line is down removes its temporary file at the next reconnect, instead of leaving it on the server.
- A reconnect that failed ended the app, or left a call waiting for ever, when the call was made in an error zone (`runZonedGuarded`).
- Workers that lose the connection together log in one first, so a changed password costs one refused login and not one for each; and when the retry five minutes later fails on the network, no worker stays disconnected.
- A watch no longer loses a change made right after it starts, or right after the `overflow` event of its reconnect: it has started once the server has its request.

### Docs
- The connection topic shows `checkConnections` and `pauseChecks` in a Flutter app, and the settings with their new defaults.

## [0.6.1] - 20-12-2026

### libsmb2-r19
**Windows**
- The arm64 library's libcrypto runs OpenSSL's aarch64 assembly, as the other platforms do, instead of its plain C code.

**All platforms**
- A sync call can be interrupted from another thread through a descriptor: it returns at once, and the connection stays up.
- A listing sends the close of the directory in its first compound: a small directory takes one round trip instead of two.
- `smb2_open_read` opens a file and reads its first part in one compound, and leaves the file open for the rest.

### All platforms
**Added**
- `Smb2Pool.connect` and `Smb2Client.connect` take `connectTimeout`, which bounds the connections, and the pool's reconnects, instead of the calls' `timeout`.
- `Smb2Pool.connect` takes `idleCheck`, off by default: a worker idle that long, the device's sleep included, checks its line with an echo, on a timer and before its next call, and reconnects when it is dead, so the call does not wait out its timeout; when that reconnect fails and no other worker is live, the call fails with its error at once. A value under a second is refused.
- `Smb2Pool.connect` and `Smb2Pool.listSharesOn` take a `cancelToken`, which ends them with a `cancelled` error.
- `streamFile` takes `start` and `end`, to stream a part of a file from the point a player seeks to.
- A pool handle opened for reading knows the `size` of its file, and every pool handle has `read`, `write` and `close`.

**Changed**
- Cancelling a call stops the sync worker at once: the read, write, listing, stat or open for reading in progress returns, and the connection stays up. A cancelled `writeFile` or `writeFileRange` may leave part of its data written, as a dropped connection would; `uploadFile` still renames into place only when complete.
- A call cancelled while it waits for its worker is skipped, and never reaches the server.
- `readFile` of a file that two requests carry takes two round trips instead of four, and a larger one opens with its next part.
- `readFileRange` past one request, and `streamFile`, open the file with their first part in the same request.
- On a server whose MaxReadSize is under 1 MiB, the open still brings the first part, as much of it as one request carries.
- `Smb2Client.readFileRange` past one request opens the file with its first part in the same request, as the pool's does.
- `listDirectory` of a small directory takes one round trip instead of two, with the close sent in the same compound.
- After a reconnect, `mkdir`, `rmdir`, `deleteFile` and `rename` look at the share: they succeed when done, and are sent again once when not. When the reconnect fails and no other worker is live, the failure comes at once, without a second wait for a connection.
- When one worker's line drops, the pool checks the other idle workers at once instead of waiting for a call to fail on them.
- A watch on a pool waits for its changes or its stop, instead of waking every 200 ms.
- The connection topic tells how to choose the pool's settings, with a media player as the example.
- The bundled libsmb2 is `libsmb2-r19`, and a libsmb2 of your own, set through `hooks.user_defines`, must be a build of libsmb2-scripts at that release.

**Fixed**
- `Smb2Watcher.next` no longer spins when every poll of its socket fails: after 100 in a row the watch fails with `connection`.
- A server that answers the read sent with the open with fewer bytes than the file has there, as it may, no longer ends `readFile`, `readFileRange` and `streamFile` early: the rest is read through a handle.
- A cancelled `Smb2Pool.connect`, or a `disconnect` while a worker reconnects, no longer leaves a connection and a session open on the server: a worker still connecting logs off once it has connected, instead of being killed in its connect.
- On a 32-bit device, reading a file of 4 GiB or more whole fails with `invalidParam` instead of overrunning its buffer.
- A poll cut short by a signal, as the Dart VM's profiler does about once a millisecond in a debug app with DevTools, no longer counts as a failed poll: a pipelined worker dropped its connection after 100 of them.

## [0.6.0] - 15-12-2026

### libsmb2-r18
**HarmonyOS**
- New libraries for arm64-v8a and x86_64, built with the OpenHarmony 7.0 SDK against the musl of API 12, with 16 KB pages.

**Tizen**
- New libraries for the armv7l TVs and the x86_64 emulator, built against the glibc 2.30 of Tizen 6.0 with softfp floats.

**tvOS**
- A new xcframework for the Apple TV and its simulator, from tvOS 13.0, built as the iOS one with the tvOS SDKs.

**All platforms**
- Built from upstream master of 14-12-2026, which now carries the aligned allocations and the compound skip that `libsmb2-r17` patched in.

### HarmonyOS
**Added**
- OpenHarmony and HarmonyOS 5.0 or later through Flutter-OH 3.41.9, whose build the hook knows from the OpenHarmony SDK's compiler.
- The user define `ohos: true` marks a HarmonyOS build whose compiler sits outside the SDK layout the hook recognises.

### Tizen
**Added**
- Tizen 6.0 TVs through flutter-tizen; the x64 build for the TV emulator needs the user define `tizen: true`.

**Changed**
- A 32-bit arm Linux build now bundles the Tizen library, and a tool for another Linux there sets `tizen: false` to stop as before.

### tvOS
**Added**
- Apple TV through flutter-tvos on Flutter 3.50 or later, once `flutter config --enable-dart-data-assets` lets it run build hooks.
- On tvOS the user define `tvos_simulator: true` bundles the simulator's slice instead of the Apple TV one.

### All platforms
**Changed**
- `hooks` and `code_assets` are accepted from 2.0.2 and 1.2.1, the versions Flutter-OH 3.41 resolves, instead of 2.2.0.
- Directories are opened with libsmb2's own directory flag, so the open flags no longer depend on the C library's values for each CPU.
- `Smb2ErrorType.fromErrno` reads the errno of `ohos` as Linux's and that of `tvos` as Apple's, as their C libraries define them.
- The bundled libsmb2 is `libsmb2-r18`, and a libsmb2 of your own, set through `hooks.user_defines`, must be a build of libsmb2-scripts at that release.

### CI
**Added**
- A changes gate skips the device runs and the app builds when only the docs changed, or the same commit already passed on another branch.
- CI compares the API with the latest version on pub.dev, and a break fails the run unless this version's entry states it as **Breaking**.
- CI measures the line coverage of `lib` by the unit and packaging suites on Linux, and fails under a floor that only rises.
- `test_app/` runs its server group on macOS and the iOS simulator against Samba from Homebrew, and on Windows against the system's SMB server.

**Changed**
- The tests are split into `test/unit` and `test/packaging`, beside `test/integration`, `test/hostile` and the CI script tests in `test/ci`.

## [0.5.3] - 14-12-2026

### libsmb2-r17
**All platforms**
- Built from upstream master of 05-12-2026, which now carries the listing length, the half-written timeout and the UTF-16 reads.
- A reply inside a compound that no request waits for any more no longer drops the replies chained after it.
- A long chain of such replies ends the connection cleanly, instead of freeing a buffer twice.
- On 32-bit targets the decoded replies are 8-byte aligned, where an ARMv7 build could fault with SIGBUS on their 64-bit fields.
- On SMB 3.1.1 the last reply of a logon must be signed unless the session is guest or anonymous, so the negotiation is authenticated.
- A logon with a password that the server turns into guest fails, as current Windows refuses it, since a forged guest reply would turn signing off.
- AES-128-GCM is offered ahead of AES-256-GCM, for servers that take the client's first choice: as safe here, and cheaper.
- Creating a connection fails instead of using a weak generator when the system has no random source ready.
- A small file read in one round trip keeps its replies under the server's `MaxTransactSize`, past which ksmbd drops the close.
- `ECHO` goes outside the session, unsigned and in the clear, as Samba and the Linux client send it, so ksmbd before Linux 7.3 answers it.
- The signature ksmbd puts over the wrong bytes on a read or share-connect error is checked over those bytes, so its status gets through.
- Deleting a file sets its delete disposition, as Windows does, so `deleteFile` on a directory fails on ksmbd as on other servers.
- On ksmbd, which opens a symbolic link only for delete on close, deleting one retries that way and removes the link.
- A directory open for a listing or a watch shares delete, as on Windows, so ksmbd allows renames inside a watched directory.

**Windows**
- The random numbers of a logon and of sealing come from the system's `BCryptGenRandom`, now in upstream itself.

### All platforms
**Changed**
- A share that allows guests is reached without a user: a user the server maps to guest now fails with `accessDenied`.
- The bundled libsmb2 is `libsmb2-r17`, and a libsmb2 of your own, set through `hooks.user_defines`, must be a build of libsmb2-scripts at that release.

**Fixed**
- A watch that the server refuses or ends with an error reports its NT status and the matching type, instead of `unknown`.
- `readFile` and `readFileRange` of more than about 1 MiB work on ksmbd, which dropped the reply of the close and failed them.
- On ksmbd before Linux 7.3, `echo` no longer fails the connection with a reply it took as unsigned or unencrypted.
- On ksmbd with signing, a missing share or a read past the end reports its status, instead of failing the connection.
- Another client can rename or delete a watched directory, instead of failing with `inUse`; a deleted one ends the watch with `notFound`.

## [0.5.2] - 30-11-2026

### libsmb2-r16
**All platforms**
- A small file is read or written in one round trip, its open, read or write and close sent together.
- A listing sends its first two queries with the open of the directory: a small directory takes two round trips instead of four.
- On SMB 3.1.1, a request sealed with AES-GCM is encrypted straight from its buffers, without being copied first.
- The UTF-16 names of a reply, as in the NTLM challenge of a logon, are read without an unaligned load, which can crash 32-bit ARM.

### All platforms
**Added**
- `Smb2Pool.connect` takes `pipelined` (experimental): a worker keeps reads, in parts of 512 KiB, and stats in flight together on one connection.
- On a pipelined worker a `stat`, `exists`, `fileSize`, `statvfs` or `echo` no longer waits for a whole chunk, and streams keep two reads queued.

**Changed**
- `readFile`, `readFileRange`, `writeFile` and `writeFileRange` of a small file take one round trip instead of three, on the pool and on `Smb2Client`.
- `copy` and `copyTree` have the server copy the data itself, 16 MiB a request, and copy through this machine only when it refuses.
- `copyTree` creates each directory with a single request, several at once, and skips the existence check inside directories it just made.
- `downloadToFile`, `uploadFile` and a client-side `copy` reuse a few native buffers instead of allocating one for every chunk.
- With more than one worker, `uploadFile` and `streamWrite` keep the next chunk queued on the worker while the server takes the current one.
- The bundled libsmb2 is `libsmb2-r16`. A libsmb2 of your own, set through `hooks.user_defines`, must be a build of libsmb2-scripts at `libsmb2-r16`.

**Fixed**
- A write repeated after a reconnect no longer opens the file a second time when another call on the same handle already reopened it.
- A client dropped without `disconnect()` while it watches, or a pipelined worker that dies, closes its connection, so the server frees its files at once.
- A pipelined worker killed after a logoff that timed out no longer aborts the process inside one of libsmb2's callbacks.

## [0.5.1] - 29-11-2026

### libsmb2-r15
**All platforms**
- A large directory lists in far fewer round trips: each request asks for as much as the server negotiated.
- On SMB 3.1.1, signing uses AES-GMAC when the server offers it, several times faster than AES-CMAC.
- A request that times out half written closes the connection, instead of corrupting the next one.

### All platforms
**Added**
- `Smb2Pool.connect` takes `interactiveWorkers`: workers kept for the calls of one round trip, so a `stat` no longer waits behind a transfer.

**Changed**
- `streamDirectory`, `copyTree` and the recursive `rmdir` list several directories at once, one per worker that serves them, in the same order.
- `copyTree` copies as many files at once as the pool has workers for transfers.
- With more than one worker, `streamFile` and `downloadToFile` keep two reads queued: at most three chunks are in memory.
- `readFileRange` past the end of the file returns what is left, instead of failing with `invalidParam` for a large `length`.
- Opening a file to read it no longer asks the server for its size apart: one round trip fewer.
- `copy` checks the source and the destination at the same time.
- The bundled libsmb2 is `libsmb2-r15`. A libsmb2 of your own, set through `hooks.user_defines`, must be a build of libsmb2-scripts at `libsmb2-r15`.

## [0.5.0] - 21-11-2026

### libsmb2-r14
**All platforms**
- Built from upstream master of 20-11-2026: libsmb2 7.0.0, upstream's first release since 6.2, and the fixes after it. Upstream now carries the fixes of r12 and r13 that were sent to it from libsmb2-scripts.
- A server that negotiates a read size of 0 can no longer make a read write past the end of the caller's buffer.
- A signed compound reply that arrives over several reads of the socket has the signature of each of its parts checked.
- Closing a connection frees the files and directories still open on it: a client dropped without `disconnect()` no longer leaks them.
- A write reply that claims more bytes than were sent fails, instead of moving the offset past data that was never written.
- The read and write sizes a server negotiates are capped at 8 MiB, so a forged one no longer becomes the size of a buffer.
- A directory listing whose entries overlap fails, instead of filling memory with entries a few bytes apart.
- A path longer than a CREATE request can name fails, instead of opening the root of the share.

### All platforms
**Changed**
- The bundled libsmb2 is `libsmb2-r14`. A libsmb2 of your own, set through `hooks.user_defines`, must be a build of libsmb2-scripts at `libsmb2-r14`.
- A connect whose session setup the server never completes fails with `accessDenied`, as other failed session setups do; it was `auth`.

## [0.4.1] - 15-11-2026

### libsmb2-r13
**All platforms**
- A server can no longer stop the app with oplock break notifications nobody asked for: libsmb2 acknowledged each one, and the reply to the acknowledgement made it call address 0. No memory was written.
- A reply that stops arriving after its header, during the connect too, fails with `timeout` instead of keeping the call waiting for ever. A large reply that keeps arriving is not cut.
- A connect whose session setup the server never completes fails after sixteen legs.
- After a reply that could not be parsed, closing the connection no longer runs the callbacks of the requests still queued on data freed long before.
- A call on a connection libsmb2 has closed fails at once with `connection`, not after its timeout.
- On SMB 3.1.1 a logon the server maps to guest reaches a share that allows guests: its TREE_CONNECT is no longer signed with a key the session does not have.

### All platforms
**Changed**
- The bundled libsmb2 is `libsmb2-r13`. A libsmb2 of your own, set through `hooks.user_defines`, must be a build of libsmb2-scripts at `libsmb2-r13`.

**Fixed**
- `Smb2Client.listShares()` and `Smb2Pool.listSharesOn()` take `seal`, `signing` and `version`, as `connect()` does: the share list travelled unsigned unless the server asked otherwise.
- A server that cannot sign what `signing: true` requires fails with `accessDenied`, as a server that cannot encrypt does; it was `inUse`, which a caller retries.
- A reply that fails its signature while connecting fails with `connection`, as it does afterwards; it was `invalidParam`.

## [0.4.0] - 14-11-2026

### Contributions
- [@KuZaRV99](https://github.com/KuZaRV99): found that an upload which reconnects cannot rename its temporary file, and why ([libsmb2-scripts#1](https://github.com/ales-drnz/libsmb2-scripts/pull/1)).

### libsmb2-r12
**All platforms**
- A read or write at the end of the file reports 0 bytes, never a field of the server's error reply.
- A read or write whose request cannot be built no longer leaks its call data.
- `unlink` and `mkdir` report the first failure of their request, with its NT status.
- A time the server does not keep, or one before 1970, is 0 instead of a date in the year 60056.
- `smb2_open2()`, patched in, opens one file so that it can be renamed or removed while it is open.
- Every library is built with a stack protector and `_FORTIFY_SOURCE=2`.

**Linux and Android**
- The libraries are linked with full RELRO.

### All platforms
**Breaking**
- A libsmb2 of your own, set through `hooks.user_defines`, must be a build of libsmb2-scripts at `libsmb2-r12`. See MIGRATION.md.
- `Smb2Client.readFileChunked()` fails with `io` when the file shrinks while it is read, where it stopped early without an error.

**Changed**
- A client that has watched keeps its connection until `disconnect()`: neither the garbage collector nor the end of its isolate frees it.
- The temporary files of `uploadFile()`, `copy()` and `copyTree()` end in 16 hex digits instead of 8.

**Fixed**
- An isolate that ends while its `Smb2Client` is watching no longer aborts the whole app.
- `uploadFile()`, `copy()` and `copyTree()` finish after the server stopped answering in the middle, and leave no temporary file: their rename failed with `inUse`.
- A reply that counts more bytes than the read or write asked for fails with `io` instead of reading past the buffer.
- `Smb2Stat` gives a time the server does not keep as the Unix epoch.
- A second `Smb2Pool.disconnect()`, made while the first is closing the workers, completes with it instead of at once.
- A pool with `timeout: Duration.zero` no longer fails to connect, or to reconnect, after 15 seconds.
- `uploadFile()` reports a missing folder of the local file as `notFound` on Windows too.
- `Smb2CancelToken.cancel()` reaches every call that uses the token, also when one of them throws.
- A download that fails in the build hook closes its file, and a failed unzip leaves no folder behind.

### Docs
- `readFileChunked()` says when it closes its handle.

## [0.3.0] - 8-11-2026

### libsmb2-r11
**All platforms**
- libsmb2 is upstream master of 7-11-2026 (a52c157).
- A zero-length read or write no longer fails.
- A copychunk error reply is read in the format the server sent it.
- Lease and oplock breaks and their acknowledgements are encoded and decoded right.
- Signing and encryption go through OpenSSL 3.5's libcrypto, linked in statically.
- A sealed session on SMB 3.1.1 uses AES-256-GCM or AES-128-GCM, as the server picks, instead of AES-128-CCM.
- Each library carries libcrypto, and is five to thirteen times larger.
- `smb2_rename2()`, patched in, lets a rename replace an existing file.
- `smb2_scripts_release()`, patched in, returns the release the library was built as.

**Windows**
- A directory can be opened as a handle, which a watch needs.

### All platforms
**Breaking**
- The names deprecated in 0.2.0 are gone: `Smb2Client.open()`, `Smb2Handle.isValid`, `openFileHandle`, `openFileHandleWrite`, `readHandle`, `writeHandle`, `fsync` and `ftruncate` of `Smb2Client`, `timeoutSeconds:`, the `Smb2Pool.listShares()` instance method, `isCanceled:`, `Smb2PoolHandle.closed` and `refreshFinalizer()`, `Smb2Exception.isConnectionError` and `errorCode`, `Smb2ErrorType.isConnectionError`, `fileNotFound` and `classify()`.
- `Smb2Pool.streamWrite()` returns the bytes written, as a `Future<int>`.
- A libsmb2 of your own, set through `hooks.user_defines`, must be a build of libsmb2-scripts at `libsmb2-r11`: with any other, or upstream libsmb2, connecting fails with an `Smb2Exception` of type `notSupported`. See MIGRATION.md.

**Added**
- `Smb2Pool.watch()` streams the changes to a directory as `Smb2ChangeEvent`s, with `Smb2ChangeAction` and `Smb2ChangeFilter`.
- A watch of `Smb2Pool` runs on a connection of its own, which reconnects by itself.
- `Smb2Client.watch()` returns an `Smb2Watcher`.
- Ending a watch waits for its request in flight, up to about 15 seconds when the server hangs.
- `rename(overwrite: true)` in `Smb2Pool` and `Smb2Client` replaces an existing file in one request.
- `link()` makes a hard link and `symlink()` a symbolic link, in `Smb2Pool` and `Smb2Client`.
- `mkdir(recursive: true)` and `rmdir(recursive: true)` in `Smb2Pool` work like `mkdir -p` and `rm -r`.
- `rmdir(recursive: true)` refuses the share root, stops at the first failure, and never goes through a link to a directory that Samba follows.
- `Smb2Pool.streamDirectory()` lists a directory as a stream, and a whole tree with `recursive`, where a link never makes a loop.
- `Smb2Stat.fileId`, the server's id of the file.
- `Smb2Pool.copy()` and `copyTree()`, with progress.
- `Smb2Pool.uploadFile()`, the counterpart of `downloadToFile()`.
- `streamWrite()` takes `onProgress` and `length`.

**Changed**
- The build hook needs `code_assets` ^2.2.0.
- When `downloadToFile()` cannot write the local file, or `uploadFile()` cannot read it, `Smb2Exception.path` is that local path instead of the remote one.

### Docs
- The guides cover watches, links, copies, trees, uploads, renames that replace, and encryption.
- The guides say what Windows 11 24H2 and Windows Server 2025 require: signed sessions, and no guest logon.
- NOTICE lists OpenSSL, whose Apache-2.0 licence ships with the libraries.
- `Smb2Client` explains why a request in flight cannot be cancelled.

## [0.2.5] - 5-11-2026

### libsmb2-r10
**All platforms**
- A request on an encrypted session is never sent in the clear.
- A reply longer than the read asked for, or for another command, is refused.
- The NTLM logon no longer sends uninitialised memory to the server.

**Android**
- A logon with a password and no user no longer reads out of bounds on `armeabi-v7a`.

## [0.2.4] - 2-11-2026

### Docs
- A shorter README, with the guide moved to topics of the API reference.

## [0.2.3] - 22-10-2026

### Docs
- The README and MIGRATION.md ask for Flutter 3.47 in an app, not 3.38: on an older Flutter, `pub get` cannot resolve the build hook's dependencies.

## [0.2.2] - 21-10-2026

### Contributions
- [@freeKC](https://github.com/freeKC): reported that a user with an empty password logged on anonymously, and proposed the fix ([#4](https://github.com/ales-drnz/dart_smb2/issues/4)).

### Breaking
- `password: ''` with a user is a logon as that user: for an account that has a password it fails with `auth`, where it logged on anonymously.

### Fixed
- A user with an empty password logs on as that user, so a server that refuses anonymous logons, such as the Freebox Server, can be reached ([#4](https://github.com/ales-drnz/dart_smb2/issues/4)). Without a user, an empty password still logs on anonymously.

### Docs
- `Smb2Client.connect`, `listShares` and `Smb2Pool.connect` describe the credentials: no user, or a null password, means an anonymous logon, not guest.

## [0.2.1] - 13-10-2026

### Docs
- Changes to the README.

## [0.2.0] - 13-10-2026

A revision of the whole package. See [MIGRATION.md](MIGRATION.md) for the changes to make in an app.

### Breaking
- dart_smb2 is a plain Dart package: a build hook bundles libsmb2, and the Flutter plugin (Gradle, CocoaPods, SwiftPM, CMake) is gone. It needs Dart 3.10, Flutter 3.38 in an app, and `minSdk` 24 on Android, which the hook now checks.
- `Smb2Exception` takes named arguments (`type:`, `ntStatus:`, `errno:`, `path:`, `cause:`) and is `final`.
- `Smb2ErrorType` gains `notEmpty`, `isADirectory`, `inUse`, `notSupported`, `state` and `cancelled`, and `fileNotFound` becomes an alias of `notFound`: the values, their order and `toString()` change. A closed pool or handle and a client that is not connected report `state`, not `unknown`.
- `Smb2Exception.errno` and the deprecated `errorCode` are the errno of the failed call (for an open or a listing, of the server's status), and null for a transport failure: 0.1.x read whatever status an earlier call had left.
- `Smb2Pool.downloadToFile()` takes the destination as a `String` path and writes it atomically.
- `Smb2Client.listShares()` is static, and `Smb2Client` methods throw `state` on a closed or foreign handle.
- `mkdir`, `rmdir`, `deleteFile` and `rename` are not repeated after a network failure.
- `rmdir` of a file fails with `notADirectory` (it deleted the file), `deleteFile` of a directory, or of a link to one, with `isADirectory` (it deleted an empty one, and did nothing on one with entries), and `truncate` of a directory with `isADirectory` (it did nothing).
- `Smb2Pool.connect(workers: 0)` throws `invalidParam`.
- `Smb2Stat` requires `accessed` and `changed`, the public types are `final`, `Smb2PoolHandle` no longer exposes `worker`, `id` and `markClosed()`, and the `Smb2File` constructor is internal.

### Added
- `Smb2CancelToken`, taken by every call on a connected `Smb2Pool` except `closeHandle()`, `disconnect()` and the deprecated `listShares()`.
- `Smb2Exception.isNetworkFailure`, `isTransient`, `isNotFound`, `isCancelled`, `isAuthError`, `ntStatus` and `errno`.
- `Smb2ErrorType.fromFailure()`, which `classify()` now calls.
- `Smb2Stat.accessed`, `changed`, `attributes` and `isHidden`, and times to the microsecond.
- `Smb2ShareInfo.remark` and `Smb2ShareType.temporary`.
- `Smb2Client.maxReadSize` and `maxWriteSize`.
- `Smb2Pool.openFileWrite(truncate:)`, `isClosed` and `defaultChunkSize`.
- `hooks.user_defines.dart_smb2.libsmb2`, to bundle a local libsmb2.
- A `NOTICE` on the LGPL-2.1 libsmb2 that apps bundle.

### Changed
- The error type comes from the server's NT status and from per-platform errno tables: Windows errors were misread. A status counts only when the server answered this call with it.
- A host name that does not resolve and libsmb2's generic failures are `connection` errors; a server out of resources is `inUse`; a read-only share is `accessDenied`.
- `streamFile()` reads one chunk ahead, 4 MiB by default; `downloadToFile()` writes at the disk's pace.
- Calls go to the least busy worker, and the workers connect in parallel.
- A cancelled call returns at once, also while it waits for a reconnect or a slot.
- `disconnect()` aborts a reconnect in progress instead of waiting for its connect.
- Leaving or cancelling a stream, a download or `withFile()` never waits behind a read stuck on the network.
- A worker that dies is reconnected at once. While a slot cannot reconnect, the other workers serve its calls and it retries in the background; after the server refuses the credentials, the pool tries one login every 5 minutes.
- Reads reach the calling isolate in native buffers, without a copy.
- `streamWrite()` repeats a chunk after a reconnect.
- Paths drop leading slashes and take backslashes.
- `timeout: Duration` replaces `timeoutSeconds:`, which is deprecated.
- `Smb2ErrorType.fileNotFound` and `classify()`, `Smb2Exception.isConnectionError` and `errorCode`, and `Smb2PoolHandle.closed` and `refreshFinalizer()` are deprecated: use `notFound` and `fromFailure()`, `isNetworkFailure` and `errno`, and `isClosed`.
- `Smb2Client.open()`, `openFileHandle()`, `openFileHandleWrite()`, `readHandle()`, `writeHandle()`, `fsync()` and `ftruncate()` are deprecated: use `Smb2Client()`, `openFile()`, `openFileWrite()`, `readFromHandle()`, `writeToHandle()`, `fsyncHandle()` and `ftruncateHandle()`.
- `isCanceled:` on `streamFile()` and `downloadToFile()`, and the instance `Smb2Pool.listShares()`, are deprecated: use `cancelToken:` and `Smb2Pool.listSharesOn()`.

### Fixed
- Closing a handle twice freed it twice and aborted the process.
- `readFileRange()` came back short, and `readFileChunked()` skipped data, for reads above the server's MaxReadSize; a read of 4 GiB or more failed.
- A handle on a worker replaced by a reconnect failed for good.
- `Smb2Pool.connect()` hung when a worker isolate died before connecting, and reported `unknown` for wrong credentials.
- `disconnect()` during a reconnect left a worker and its session alive, or threw an unhandled `RangeError`.
- `downloadToFile()` emptied the destination when the remote file was missing.
- A plain `dart test` ran the integration suites, which failed now and then.

### Build
- libsmb2 is upstream master of 11-10-2026 (e94eee9), which hardens the handling of signed and encrypted replies.
- `stat` tells a symbolic link from other reparse points, such as cloud files, which it used to report as links.
- `rmdir` and `unlink` check what they remove, `truncate` refuses a directory, and a request that times out before it is sent fails with `timeout` instead of hanging.
- Pools that connect and disconnect at once no longer race on libsmb2's context list.
- The Linux libraries need glibc 2.25 or later instead of 2.38, and every library is stripped and exports libsmb2's API only.
- The binaries are built and verified on GitHub's runners; each release carries `manifest.json`, `SHA256SUMS` and the LGPL texts.
- The build hook stops a download that hangs, retries it, and names the user define to set when it fails.
- CI analyzes the package, tests it on Linux, macOS and Windows and against Samba, builds an app for every platform, and runs `test_app/` on Android, iOS, Linux, macOS and Windows.
- The example is one Dart file instead of a Flutter app.
- Updated binaries to `libsmb2-r9` across all platforms.

## [0.1.3] - 19-09-2026

### Contributions
- [@laurentiugh](https://github.com/laurentiugh): reported the crash on a timed-out open, traced it to the double free in the bundled libsmb2 and verified the fix against a locally patched build ([#3](https://github.com/ales-drnz/dart_smb2/issues/3)).

### Build
- Opening a file or listing a directory on a share that stopped answering no longer kills the app with a native abort, which Dart cannot catch. The call now throws `Smb2Exception` with `Smb2ErrorType.timeout` once `timeoutSeconds` elapses, and `Smb2Pool` reconnects as it does for any other connection error.
- Every file open no longer leaks a few bytes of native memory.
- Updated binaries to `libsmb2-r8` across all platforms.

## [0.1.2] - 24-08-2026

### Security
- Windows now draws the NTLMv2 client challenge, the SMB 3.1.1 preauth salt and the AES-CCM nonce from the system CSPRNG (CNG `BCryptGenRandom`) instead of `rand()`.

### Build
- Rebased the bundled libsmb2 to upstream master 2026-08-14, picking up the August 2026 security hardening series.
- Share enumeration now uses upstream's rewritten minimal DCE/RPC; the previous code's unaligned accesses were the prime suspect for the arm32 crash in [#2](https://github.com/ales-drnz/dart_smb2/issues/2).
- Updated binaries to `libsmb2-r7` across all platforms and regenerated the ffigen bindings against the r7 headers.
- The [`libsmb2-scripts`](https://github.com/ales-drnz/libsmb2-scripts) build infrastructure is now public and patch-based — the corresponding source for the LGPL-2.1 libsmb2 binaries ([#2](https://github.com/ales-drnz/dart_smb2/issues/2)).

## [0.1.1] - 19-07-2026

### Added
- `setFileTimes(path, {modified, accessed})` on both `Smb2Client` and `Smb2Pool` — set the remote last-modified and/or last-accessed time of a file or directory. Fields left `null` are unchanged on the server. Useful for file manager, backup, and sync apps that preserve local timestamps on upload ([#1](https://github.com/ales-drnz/dart_smb2/issues/1)).

### Build
- Patched libsmb2 with a new `smb2_utimes` / `smb2_utimes_async` API (compound CREATE + SET_INFO `FILE_BASIC_INFORMATION` + CLOSE, modeled on `smb2_truncate`). Timestamps travel as fixed-width microseconds-since-epoch scalars, so the FFI ABI is identical on every platform including 32-bit Android.
- Updated binaries to `libsmb2-r6` across all platforms.

## [0.1.0] - 28-05-2026

### Changed
- General refactor of the code.
- Rewrote the FFI layer with ffigen and simplified the internals; temporary native memory is now freed automatically.
- `Smb2Client.open()` no longer takes a path; the native library already loads automatically.

### Removed
- `CachedSmb2Pool` and built-in caching. The pool no longer caches `stat` / `listDirectory` — cache at your own layer if you need to.

### Fixed
- `listDirectory` and `listShares` now work correctly on 32-bit Android.
- `readlink` handles long symlink targets correctly.
- File paths containing NUL characters are rejected instead of being silently cut short.
- Pool operations no longer hang if a worker dies mid-request — they fail fast and reconnect.
- Interrupted downloads now raise an error instead of finishing short and silent.
- Several handle and reconnect edge cases under heavy concurrency are handled cleanly.

## [0.0.8] - 25-05-2026

### Fixed
- General minor fixes.

## [0.0.7] - 25-05-2026

### Docs
- Branding realignment with the rest of the libraries.

### Build
- Improvements to Swift Package Manager on both iOS and macOS.
- iOS and macOS now ship a dynamic xcframework.
- Bumped minimum deployment targets to iOS `15.0` and macOS `12.0`.
- Added Android `armeabi-v7a` (32-bit ARM), Linux `aarch64` and Windows `arm64` binaries.
- Updated libs to `libsmb2-r5` across all platforms.

## [0.0.6] - 24-04-2026

### Added
- `Smb2Pool.withFile(path, body, {knownSize})` and scoped `Smb2File` — opens a read handle, runs the callback, guarantees `closeHandle` on any exit (exception, early return, cancellation). Replaces the `openFileWithSize` + `readFromHandle` + `closeHandle` boilerplate at every call site.
- `Smb2Pool.downloadToFile(path, File destFile, {chunkSize, onProgress, isCanceled})` — one-call download of an SMB file to a local `File` streaming through a single persistent handle.
- `onProgress(received, total)` and `isCanceled()` callbacks to `Smb2Pool.streamFile`. Cancellation throws `Smb2Exception`; the handle is always closed.
- `Finalizer` on `Smb2PoolHandle` that best-effort-closes handles leaked by the caller. Safety net only — prefer explicit `closeHandle` or `withFile` for deterministic cleanup.

### Fixed
- `streamFile` was implemented on top of `readFileRange`, which does `open + pread + close` per chunk — a 50 MiB read in 1 MiB chunks meant 50 SMB2 Create/Close pairs on the wire. It now uses a single persistent handle (1 Create + N Reads + 1 Close) and chunks at libsmb2's server-negotiated `MaxReadSize`.
- `Smb2Pool.fsyncHandle` and `ftruncateHandle` now go through the auto-reconnect path. A disconnect mid-operation previously surfaced a raw worker-send failure instead of a clean reconnect + retry.
- `closeHandle` is idempotent; calling it twice on the same handle is a no-op (previously it would fail with "Invalid handle" on the second call).

### Removed
- `Smb2Isolate`. It duplicated `Smb2Pool(workers: 1)` with a divergent error format and no auto-reconnect. Use `Smb2Pool.connect(..., workers: 1)` instead.

### Docs
- Rewrote the README around `Smb2Pool` as the default entry point. New sections: Scoped File Access (`withFile`), Download to File, Low-Level File Handles.

### Example
- New demo cards in the example app for `withFile`, `downloadToFile`, `openFileWithSize`, `fsyncHandle`, and an Error Classification card that exercises `stat` / `exists` / `deleteFile` on missing paths and reports the resolved `Smb2ErrorType`. Wired `onProgress` into the `streamFile` card.

### Build
- Patched libsmb2's completion callbacks (`create_cb_1`, `fstat_cb_1`, `getinfo_cb_3`, `trunc_cb_3`, `rename_cb_3`, `ftrunc_cb_1`) to populate the NT error on the context via `smb2_set_nterror`. Previously `stat`/`exists`/`mkdir`/`rmdir`/`deleteFile`/`rename`/`truncate`/`ftruncate` silently surfaced as `Smb2ErrorType.unknown` with `errno=0` and an empty message on any failure — so `exists()` could not detect `fileNotFound` and `mkdir()` could not detect `alreadyExists`.
- Updated binaries to `libsmb2-r4`.


## [0.0.5] - 12-04-2026

### Fixed
- Incorrect lib version in `.podspec`.


## [0.0.4] - 12-04-2026

### Fixed
- Linux `libsmb2.so` was built as ARM64 (Docker default on Apple Silicon) and failed to load on x86_64 hosts; build now forces `--platform=linux/amd64`.
- Windows `libsmb2.dll` had unbundled MinGW runtime dependencies (`libgcc_s_seh-1.dll`, `libwinpthread-1.dll`); now statically linked with `-static -static-libgcc`.
- `Smb2Exception: Poll failed` on Android and Linux during connect — patched libsmb2 `sync.c` to retry `poll()` on `EINTR` (signals from ART/Dart VM were aborting the syscall).

### Build
- Updated binaries to `libsmb2-r3`.


## [0.0.3] - 12-04-2026

### Fixed
- Transport failures (`POLLHUP`, `POLLERR`, socket read/write errors, connect failures, lost tree-id after server-side idle teardown, …) now classify as `Smb2ErrorType.connection` instead of `unknown`.


## [0.0.2] - 09-04-2026

### Added
- Write operations, write handles, file management (`mkdir`, `rmdir`, `deleteFile`, `rename`, `truncate`), filesystem info (`statvfs`, `readlink`, `echo`, `fsync`, `ftruncate`, `exists`), security options (`seal`, `signing`, `version`), `Smb2Version` enum, `Smb2StatVfs` type.

### Fixed
- libsmb2 thread safety mutex, zero-copy isolate transfers, `Smb2Isolate.disconnect()` graceful shutdown, `streamWrite` no retry on failure, unified error encoding, write loop infinite hang, `fileSize()` now throws, `truncate()` negative length validation, allocator consistency, `listdir` capacity overflow, `TransferableTypedData` fresh per retry.

### Example
- Flutter app with server management, 12 read demo cards, 10 write demo cards.

### Build
- Updated binaries to `libsmb2-r2`.


## [0.0.1+2] - 08-04-2026

### Fixed
- AndroidManifest.xml.


## [0.0.1+1] - 08-04-2026

### Fixed
- Minor fixes.


## [0.0.1] - 07-04-2026

### Added
- Initial release.
