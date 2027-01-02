## [0.8.4] - 02-01-2027

**Changed**
- In a pool with `pipelined` and several workers, small reads made one after the other, such as the covers of a list, are up to twice as fast on a connection with a long round trip.
- In a pool with `pipelined`, other calls wait much less behind a `readFile` or a `readFileRange` of several megabytes on most connections.
- In a pool with `pipelined`, `readFile` of a large file is faster on a fast connection with a long round trip.
- In a pool with `pipelined`, `streamFile` of a large file over a local network is up to three times as fast from a server with a slow CPU.
- `streamWrite` fails with `cancelled` when its token is cancelled during the last `onProgress`, in every pool.
- libsmb2 is now [libsmb2-r29](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r29).

**Fixed**
- `connect` with `seal: true` fails with `accessDenied` when the server asked for no proof of the password, instead of encrypting with keys that anyone can work out.
- A `deleteFile`, a `rename` or a write right after a cancelled read or write of the same file no longer fails with `inUse` or `accessDenied`.
- A file that a cancelled call had opened no longer stays in use for other clients while the pool is idle.
- A cancelled call no longer leaves its file open on a Windows server until the connection ends.
- In a pool with `pipelined`, a change cancelled while it waited behind another call is no longer made.
- In a pool with `pipelined`, a `disconnect` that gives up on its calls after five seconds closes their files on the server, and the program no longer crashes as it ends.
- In a pool with `pipelined`, a `writeFile` or a `writeFileRange` that `disconnect` gave up on no longer goes on writing.
- A call cancelled right after `checkConnections` no longer makes it return `false` and replace a connection that works.

## [0.8.3] - 02-01-2027

- New images and logo.

## [0.8.2] - 28-12-2026

**Changed**
- Listing a directory of 100 entries or more uses about a third less CPU.
- In a pool with `pipelined`, the streams that follow large writes take a steadier time on a connection with a long round trip.
- libsmb2 is now [libsmb2-r28](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r28).

**Fixed**
- `seal: true` fails with `accessDenied` when an SMB 3 server has encryption turned off, instead of `connection`, which looks worth another try.
- `checkConnections` no longer returns `true` on a dead connection when it follows `streamFile`, `withFile` or `readChunks`.
- `checkConnections` no longer makes an `openFile` in progress fail when the server is slow to answer.
- A program that ends with an uncaught error while a `watch` is open stops at once, instead of up to 30 seconds later.
- `copy` and `copyTree` return the bytes they copied even when a file has grown since the copy began.
- The total that `copyTree` gives to `onProgress` follows files that grow or shrink during the copy, so the progress ends at its total.
- `copy` and `copyTree` no longer count a file as copied when the server ends its copy early.

## [0.8.1] - 27-12-2026

**Changed**
- `streamWrite` sends the small pieces of its source together, so writing the stream of a file or of a web download is up to several times faster on a connection with a long round trip.
- `streamWrite` calls `onProgress` as soon as the server has taken each write.
- `streamFile` ends as soon as the last byte has arrived. The file is closed just after, so another client may find it in use for a moment longer.
- `copy` of a file of up to 1 MiB takes about half the time on a connection with a long round trip. With ksmbd the gain is smaller.
- `copyTree`, and `uploadFile` of a small file over another, end 5 seconds after a cancel when the server is silent, no longer 10.
- `mkdir` with `recursive` makes a new folder next to others with fewer requests to the server.
- A pool that has been idle for a while, or that `pauseChecks` has put to rest, frees the memory its last transfers used.

**Fixed**
- `streamWrite` no longer waits forever when its source waits for `onProgress` before it gives more data.

## [0.8.0] - 27-12-2026

**Breaking**
- The package needs the Flutter SDK, so a program that uses Dart alone stays on 0.7.7. See [MIGRATION.md](MIGRATION.md).
- The constructor of `Smb2Stat` is no longer `const`, and the dates it gets come back in UTC.

**Added**
- LG TVs with webOS 26 or later, through [flutter-webos](https://github.com/lg-flutter-webos/flutter-webos).
- Android TV, Google TV, Fire TV and Wear OS are supported.
- `uploadFile` takes `overwrite`: with `false` it fails with `alreadyExists` when something is at the path, and leaves it as it was.
- `uploadFile` takes `modified`, the last-modified time the file gets, in the same request for a file of up to 1 MiB.
- `readChunks` goes through a whole file in buffers that it uses again, to compute a hash or to send it elsewhere.

**Changed**
- The first chunk of `streamFile` is 128 KiB at most and the second ends by 960 KiB, so playback starts sooner on a slow connection.
- `withFile` opens a file and reads its first 16 KiB in one round trip, and returns without waiting for the close. `head` changes how much it reads.
- `streamFile` and downloads use less CPU, and a read encrypted with AES-GCM makes one copy less.
- A large directory listing takes much less time on the isolate that asks for it.
- `listSharesOn` returns as soon as it has the list, without waiting for the logoff.
- The library is a quarter to a third smaller on Android, and a fifth to a quarter on Linux, Windows, HarmonyOS and Tizen.
- libsmb2 is now [libsmb2-r27](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r27).

**Fixed**
- The bytes of a read can leave their isolate, as `Isolate.run` does, and are no longer freed with it.
- The last-modified time of a file can be after 19 January 2038 on 32-bit ARM too.
- A call times out even when the server keeps saying that it is still working, or sends replies to nothing it was asked.
- Listing the shares and copying on the server no longer leak memory when the server answers with an unexpected status.

## [0.7.7] - 25-12-2026

**Added**
- `connect` takes `resumeWithin`, how long a download, a stream or a read through a handle waits for the network to return: 30 seconds by default, and `Duration.zero` for no wait.
- `streamDirectory` takes `onError`, which gets the directories that cannot be read while the walk goes on.

**Changed**
- `connect` returns after the first login and the other workers join later, so a wrong password counts as one failed login instead of five.
- After a lost connection, a read fails only once `resumeWithin` has passed, even with a shorter `timeout`.
- A server that accepts fewer connections than `workers` no longer makes `connect` fail: the pool works with those it has.
- The first chunk of `streamFile` is 960 KiB at most, whatever `chunkSize` is, so playback starts sooner on a slow connection.
- `pauseChecks` and `checkConnections` now apply to watches too.
- libsmb2 is now [libsmb2-r26](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r26).

**Fixed**
- After a reconnect, a call on an open file fails with `io` if another file has taken its place, instead of going on in the new one; a file made again with the id of the old one can still go unnoticed.
- `readFile` and `readFileRange` no longer return a mix of two files when the file is replaced while they read it.
- `uploadFile`, `copy`, `writeFile` and the other whole writes fail with `diskFull` when the server finds its disk full only as it closes the file, and an upload or a copy then leaves the old file in place.
- A read through a handle goes on through another worker when its own cannot reconnect.
- A share that is missing while the server starts is found again within seconds, no longer after five minutes.
- `checkConnections` frees the reads that were waiting on a dead connection.
- On Windows, a large upload no longer loses its connection when the server is slow to take the data.
- `writeFileRange` far past the end of a file no longer fails on Windows Server.
- Replies that came before the server reset the connection are no longer lost.
- With `pipelined`, a call no longer waits for the reads in flight when the server sends faster than the app takes the data.
- On ksmbd, renaming or deleting a file right after leaving its stream no longer fails with `inUse`.

## [0.7.6] - 24-12-2026

**Changed**
- libsmb2 is now [libsmb2-r25](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r25).

**Fixed**
- On a slow connection, a listing, a read or a write no longer times out while its data is still moving.
- An upload that fails twice no longer leaves its temporary file on the share.
- A server whose name has several addresses is reached when the first one does not answer.
- A file or directory that the server opens after the request has timed out no longer stays open there.
- Writing a file of 8 MiB with `writeFile` no longer fails on Windows Server.
- `copyTree` works on ksmbd servers, where it could fail and leave temporary files that could not be removed.

## [0.7.5] - 24-12-2026

**Changed**
- libsmb2 is now [libsmb2-r24](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r24).

**Fixed**
- `deleteFile` and `rmdir(recursive: true)` no longer report a file as deleted when the server refused to delete it.

## [0.7.4] - 23-12-2026

**Changed**
- A password without a user, and `signing: true` without a password, now fail with `accessDenied` before anything is sent.
- Connecting without a password now also works on a server that requires signing, if it accepts guests; that session is not signed.
- libsmb2 is now [libsmb2-r23](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r23).

**Fixed**
- With `pipelined: true`, cancelling a call no longer cuts short a `writeFile` that was waiting behind another write, and cancelling that `writeFile` now works.

## [0.7.3] - 23-12-2026

**Contributions**
- [@kingwill101](https://github.com/kingwill101) reported that `flutter test` failed on macOS, found the cause and proposed the fix ([#7](https://github.com/ales-drnz/dart_smb2/issues/7)).

**Changed**
- libsmb2 is now [libsmb2-r22](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r22).

**Fixed**
- On macOS, `flutter test` no longer fails when the path of your project is long.

## [0.7.2] - 23-12-2026

- New README, guides, images and logo.

## [0.7.1] - 22-12-2026

**Changed**
- If someone removes or renames a file while you write it and the connection drops, the write now fails with `notFound` instead of creating a new, incomplete file.
- libsmb2 is now [libsmb2-r21](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r21).

**Fixed**
- With `seal: true`, the pool reconnects after a connection lost while a file was closing.
- The pool tries again within seconds when a server is only short of resources, instead of after five minutes.
- Cancelling `streamWrite` works at once, even while its source has no data.
- Uploads, copies and downloads work with file names up to 255 bytes long.

## [0.7.0] - 22-12-2026

**Breaking**
- A pool opens five connections by default instead of four. The fifth is kept for short calls such as listings, which stay quick during transfers.
- `idleCheck` is on by default, and checks a connection that has been idle for a minute. See [MIGRATION.md](MIGRATION.md).

**Added**
- `checkConnections()` checks and restores the connections when your app comes back to the foreground.
- `pauseChecks()` stops the checks while your app is in the background.

**Changed**
- `copyTree()` and `rmdir(recursive: true)` handle many small files at once: 200 files copy in a third of a second instead of seven, on a link with 20 ms of delay.
- Uploads up to 1 MiB and downloads up to 960 KiB need fewer round trips.
- After a reconnect, the files that were open on the lost connection are free again at once.
- libsmb2 is now [libsmb2-r20](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r20).

**Fixed**
- A cancelled or repeated write can no longer overwrite a newer one.
- A cancelled or failed `uploadFile()` or `copy()` no longer leaves a temporary file behind.
- A failed reconnect no longer ends an app that runs in an error zone.
- A wrong password after a reconnect counts as one failed logon on the server, not one for each connection.
- `watch()` no longer misses a change made right after it starts.

## [0.6.1] - 20-12-2026

**Added**
- `connect(connectTimeout:)` limits the time spent connecting, apart from the time a call may take.
- `Smb2Pool.connect(idleCheck:)` checks a connection that has been idle, so that a call does not wait on a dead one. It is off by default.
- `Smb2Pool.connect()` and `Smb2Pool.listSharesOn()` take a `cancelToken`.
- `streamFile()` takes `start` and `end`, for example to play a track from the middle.
- Pool handles have `read`, `write` and `close`, and one opened for reading knows the `size` of its file.

**Changed**
- Cancelling stops a read, a write or a listing in progress, and the connection stays up. A cancelled `writeFile()` may leave part of its data.
- Small files and small directories need fewer round trips.
- After a reconnect, `mkdir()`, `rmdir()`, `deleteFile()` and `rename()` check whether the server had already done the work, and are sent again only if it had not.
- libsmb2 is now [libsmb2-r19](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r19).

**Fixed**
- Reads no longer end early when a server sends less than it was asked for.
- A cancelled connect, or a `disconnect()` during a reconnect, no longer leaves a session open on the server.
- On 32-bit devices, reading a whole file of 4 GiB or more fails with `invalidParam` instead of overrunning memory.

## [0.6.0] - 15-12-2026

**Added**
- OpenHarmony and HarmonyOS 5.0 or later, with Flutter-OH 3.41.9.
- Tizen 6.0 TVs, with flutter-tizen. The TV emulator needs the user define `tizen: true`.
- Apple TV, with flutter-tvos on Flutter 3.50 or later. The simulator needs the user define `tvos_simulator: true`.

**Changed**
- A build for 32-bit arm Linux now bundles the Tizen library, unless you turn that off. See [MIGRATION.md](MIGRATION.md).
- `Smb2ErrorType.fromErrno()` reads the error numbers of tvOS as Apple's.
- libsmb2 is now [libsmb2-r18](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r18).

## [0.5.3] - 14-12-2026

**Changed**
- A user that the server turns into a guest now fails with `accessDenied`. Connect without a user to reach a share that allows guests. See [MIGRATION.md](MIGRATION.md).
- On SMB 3.1.1, `connect()` fails with `accessDenied` if the server does not sign the end of the logon.
- libsmb2 is now [libsmb2-r17](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r17).

**Fixed**
- A watch that fails reports the server's error instead of `unknown`.
- Another client can rename or delete a directory you are watching.
- On ksmbd, the SMB server of the Linux kernel, reads of more than about 1 MiB, `echo()` and `deleteFile()` on a symbolic link work.
- On 32-bit ARM, some replies could crash the app.

## [0.5.2] - 30-11-2026

**Added**
- `Smb2Pool.connect(pipelined: true)`, still experimental, sends several reads at once on one connection, so a `stat()` no longer waits behind a large read.

**Changed**
- Small files are read and written in one round trip instead of three, and small directories are listed in two instead of four.
- `copy()` and `copyTree()` ask the server to copy the data, and pass it through your device only if the server refuses.
- libsmb2 is now [libsmb2-r16](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r16).

**Fixed**
- A client that is dropped without `disconnect()` while it watches closes its connection.
- A `pipelined` connection that times out while closing no longer ends the app.

## [0.5.1] - 29-11-2026

**Added**
- `Smb2Pool.connect(interactiveWorkers:)` keeps some connections for short calls such as `stat()`, so they do not wait behind a transfer.

**Changed**
- Large directories list in far fewer round trips.
- `streamDirectory()`, `copyTree()` and `rmdir(recursive: true)` work on several directories at once.
- `streamFile()` and `downloadToFile()` read further ahead when the pool has more than one connection.
- `readFileRange()` past the end of a file returns what is left, whatever the `length`.
- libsmb2 is now [libsmb2-r15](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r15).

## [0.5.0] - 21-11-2026

**Changed**
- `connect()` fails with `accessDenied` instead of `auth` when the server never completes the logon.
- libsmb2 is now [libsmb2-r14](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r14), built from version 7.0.0.

**Fixed**
- A malicious server can no longer make a read write outside its buffer, or fill the memory with a listing.
- A client dropped without `disconnect()` no longer leaks its open files.

## [0.4.1] - 15-11-2026

**Added**
- `Smb2Client.listShares()` and `Smb2Pool.listSharesOn()` take `seal`, `signing` and `version`, as `connect()` does.

**Changed**
- libsmb2 is now [libsmb2-r13](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r13).

**Fixed**
- A server can no longer crash the app with messages that nobody asked for.
- A reply that stops halfway fails with `timeout` instead of keeping the call waiting forever.
- With `signing: true`, a server that cannot sign fails with `accessDenied` instead of `inUse`.
- On SMB 3.1.1, guests can reach the shares that allow them.

## [0.4.0] - 14-11-2026

**Contributions**
- [@KuZaRV99](https://github.com/KuZaRV99) found that an upload which reconnects cannot rename its temporary file, and why ([libsmb2-scripts#1](https://github.com/ales-drnz/libsmb2-scripts/pull/1)).

**Breaking**
- `Smb2Client.readFileChunked()` fails with `io` if the file shrinks while it is read, instead of stopping early without an error. See [MIGRATION.md](MIGRATION.md).

**Changed**
- A client that has watched a directory keeps its connection until `disconnect()`.
- libsmb2 is now [libsmb2-r12](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r12).

**Fixed**
- `uploadFile()`, `copy()` and `copyTree()` finish after a lost connection, and leave no temporary file.
- An isolate that ends while its `Smb2Client` is watching no longer ends the whole app.
- `timeout: Duration.zero` no longer makes a pool give up connecting after 15 seconds.
- A date that the server does not keep is the Unix epoch, instead of one far in the future.
- `Smb2CancelToken.cancel()` reaches every call that uses the token, even if one of them throws.

## [0.3.0] - 8-11-2026

**Breaking**
- `Smb2Pool.streamWrite()` returns the number of bytes written.
- Every name deprecated in 0.2.0 is gone. See [MIGRATION.md](MIGRATION.md).

**Added**
- `watch()` tells you about the changes in a directory. On a pool it reconnects by itself.
- `copy()`, `copyTree()` and `uploadFile()` on the pool, with progress.
- `streamDirectory()` lists a directory, or a whole tree, as a stream.
- `mkdir(recursive: true)` and `rmdir(recursive: true)` on the pool.
- `rename(overwrite: true)` replaces an existing file.
- `link()` and `symlink()` create hard and symbolic links.
- `Smb2Stat.fileId`, and `onProgress` and `length` on `streamWrite()`.

**Changed**
- When a download or an upload fails because of the local file, `Smb2Exception.path` is the local path.
- The libraries are five to thirteen times larger, because they now include OpenSSL for signing and encryption.
- libsmb2 is now [libsmb2-r11](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r11).

## [0.2.5] - 5-11-2026

**Changed**
- libsmb2 is now [libsmb2-r10](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r10).

**Fixed**
- A request on an encrypted session is never sent in the clear.
- A reply that is too long, or meant for another command, is refused.
- The logon no longer sends uninitialised memory to the server.
- On 32-bit Android, a logon with a password and no user no longer reads out of bounds.

## [0.2.4] - 2-11-2026

**Changed**
- The README is shorter, and the guides moved to the API reference.

## [0.2.3] - 22-10-2026

**Changed**
- In a Flutter app, Flutter 3.47 is the minimum, which the build hook needs.

## [0.2.2] - 21-10-2026

**Contributions**
- [@freeKC](https://github.com/freeKC) reported that a user with an empty password logged on anonymously, and proposed the fix ([#4](https://github.com/ales-drnz/dart_smb2/issues/4)).

**Breaking**
- `password: ''` with a user now logs on as that user. If the account has a password, this fails with `auth`, where it used to log on anonymously.

**Fixed**
- A user with an empty password can reach servers that refuse anonymous logons, such as the Freebox Server.

## [0.2.1] - 13-10-2026

**Changed**
- Only the README changed.

## [0.2.0] - 13-10-2026

**Breaking**
- dart_smb2 is a plain Dart package, and a build hook brings libsmb2. It needs Dart 3.10, and `minSdk` 24 on Android.
- `Smb2Exception` takes named arguments, and `Smb2ErrorType` has new values. Several failures have a more precise type.
- `downloadToFile()` takes the destination as a path, and the file appears only when it is complete.
- `mkdir()`, `rmdir()`, `deleteFile()` and `rename()` are not repeated after a network failure.
- `rmdir()` refuses files, and `deleteFile()` refuses directories.
- `Smb2Client.listShares()` is static, and the public classes are `final`. See [MIGRATION.md](MIGRATION.md).

**Added**
- `Smb2CancelToken` cancels the calls of a pool.
- `Smb2Exception` has `isNetworkFailure`, `isTransient`, `isNotFound`, `isCancelled`, `isAuthError` and `ntStatus`.
- `Smb2Stat` has `accessed`, `changed`, `attributes` and `isHidden`.
- `Smb2ShareInfo.remark`, and `maxReadSize` and `maxWriteSize` on `Smb2Client`.
- `openFileWrite(truncate:)`, `isClosed` and `defaultChunkSize` on `Smb2Pool`.

**Changed**
- Error types come from the server's own status, so they are the same on every platform.
- Calls go to the least busy connection, and a lost one is replaced in the background while the others work.
- `timeout: Duration` replaces `timeoutSeconds:`, and several methods of `Smb2Client` take the names of the pool's. The old names are deprecated.
- On Linux, glibc 2.25 is enough instead of 2.38.
- libsmb2 is now [libsmb2-r9](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r9).

**Fixed**
- Closing a handle twice no longer ends the app.
- `readFileRange()` and `readFileChunked()` return all the data when a read is larger than the server allows.
- A handle works again after its connection has been replaced.
- `downloadToFile()` no longer empties the destination when the remote file is missing.

## [0.1.3] - 19-09-2026

**Contributions**
- [@laurentiugh](https://github.com/laurentiugh) reported the crash on a share that stopped answering, traced it to libsmb2 and verified the fix ([#3](https://github.com/ales-drnz/dart_smb2/issues/3)).

**Changed**
- libsmb2 is now [libsmb2-r8](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r8).

**Fixed**
- Opening a file or listing a directory on a share that stopped answering throws a `timeout` error instead of ending the app.
- Opening a file no longer leaks a few bytes of memory.

## [0.1.2] - 24-08-2026

**Changed**
- libsmb2 is now [libsmb2-r7](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r7).

**Fixed**
- On Windows, the random numbers of logons and encryption come from the system's secure generator.
- Listing shares no longer makes the memory accesses suspected of a crash on 32-bit ARM ([#2](https://github.com/ales-drnz/dart_smb2/issues/2)).

## [0.1.1] - 19-07-2026

**Added**
- `setFileTimes()` sets when a remote file or directory was last modified and accessed ([#1](https://github.com/ales-drnz/dart_smb2/issues/1)).

**Changed**
- libsmb2 is now [libsmb2-r6](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r6).

## [0.1.0] - 28-05-2026

**Breaking**
- `CachedSmb2Pool` is gone. Keep the results of `stat()` and `listDirectory()` yourself if you need a cache.
- `Smb2Client.open()` no longer takes a path.

**Fixed**
- `listDirectory()` and `listShares()` work on 32-bit Android.
- An interrupted download throws an error instead of ending short.
- Calls no longer hang when a worker of the pool dies.
- `readlink()` reads long targets, and paths with a NUL character are refused.

## [0.0.8] - 25-05-2026

**Fixed**
- Small fixes.

## [0.0.7] - 25-05-2026

**Added**
- 32-bit ARM on Android, and arm64 on Linux and Windows.

**Changed**
- The minimum is iOS 15.0 and macOS 12.0.
- libsmb2 is now [libsmb2-r5](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r5).

## [0.0.6] - 24-04-2026

**Breaking**
- `Smb2Isolate` is gone: use `Smb2Pool.connect(workers: 1)`.

**Added**
- `Smb2Pool.withFile()` opens a file, runs your function and always closes the file.
- `Smb2Pool.downloadToFile()` downloads a file in one call.
- `streamFile()` reports its progress and can be cancelled.

**Fixed**
- `streamFile()` opens the file once instead of once for each chunk.
- `exists()`, `mkdir()` and other calls report the real error instead of `unknown`.
- `fsyncHandle()` and `ftruncateHandle()` reconnect like the other calls, and `closeHandle()` can be called twice.

## [0.0.5] - 12-04-2026

**Fixed**
- The podspec has the right version of the library.

## [0.0.4] - 12-04-2026

**Fixed**
- On Linux x86_64 and on Windows, the library loads.
- On Android and Linux, connecting no longer fails with "Poll failed".

## [0.0.3] - 12-04-2026

**Fixed**
- Lost and refused connections are reported as `connection` instead of `unknown`.

## [0.0.2] - 9-04-2026

**Added**
- Writing files, `mkdir()`, `rmdir()`, `deleteFile()`, `rename()`, `truncate()`, `exists()`, `statvfs()`, `readlink()` and `echo()`.
- `seal`, `signing` and `version` choose how the connection is protected.

**Fixed**
- `fileSize()` throws when it fails, `streamWrite()` is not repeated after a failure, and a write no longer hangs.

## [0.0.1+2] - 8-04-2026

**Fixed**
- The Android manifest is right.

## [0.0.1+1] - 8-04-2026

**Fixed**
- Small fixes.

## [0.0.1] - 7-04-2026

**Added**
- Initial release.
