# Migrating to 0.8.0

Your Flutter app keeps building, unless it makes an `Smb2Stat` with `const`. Read on if you use the package without Flutter, if your code works out positions from `chunkSize`, or if it calls `withFile` on files that are being written.

## If you use Dart without Flutter

The package is now a Flutter plugin on webOS, so `dart pub get` asks for the Flutter SDK. There are two ways on:

- **Install Flutter.** The `dart` that comes with it gets the package and runs your program as before. Nothing in your code changes.
- **Stay on 0.7.7.** It is the last version for the Dart SDK alone. Ask for that version, `dart_smb2: 0.7.7`, in your `pubspec.yaml`.

## What behaves differently

- **The first chunks of `streamFile` are smaller.** The first has 128 KiB at most, whatever `chunkSize` is, and one more within the first 960 KiB can be shorter than the others. Add up the lengths of the chunks to know where you are.
- **`withFile` reads the first 16 KiB as it opens the file.** For a file that another program is writing to, pass `head: 0` and each read asks the server. Your code also goes on before the server has closed the file, which matters if you rename or delete it right after. `head: 0` waits for that too, as before.
- **`withFile` does not hold the file still.** While your code runs, another program can rename or delete the file, and your reads go on. With `head: 0`, or a handle from `openFile`, it cannot, as before.
- **The dates of `Smb2Stat` are always in UTC.** They are for what the server sends. A date in local time that you give to its constructor now comes back in UTC, the same moment. The constructor is no longer `const`.

# Migrating to 0.7.7

Your code keeps building. Read on if it works out positions from `chunkSize`, or if it relies on a read failing soon after the network goes.

## What behaves differently

- **The first chunk of `streamFile` is smaller.** It has 960 KiB at most, whatever `chunkSize` is. Add up the lengths of the chunks to know where you are.
- **Reads wait for the network.** After a lost connection, a download, a stream or a read through a handle goes on trying for 30 seconds. `resumeWithin: Duration.zero` gives you the error as soon as before.
- **`connect` returns after the first connection.** The others join a moment later, and a server that accepts fewer no longer makes it fail.
- **Watches pause with the pool.** After `pauseChecks`, a watch that loses its connection waits for `checkConnections`. Call it when your app comes back.
- **A replaced file is an error.** After a reconnect the call fails with `io`, where it used to go on in the new file.
- **A disk found full at the end is an error.** An upload, a copy or a whole write fails with `diskFull` when the server says so only as it closes the file.

# Migrating to 0.7.0

Your code keeps building. Read on if your server limits the number of connections.

## If your server limits connections

A pool now opens five connections instead of four, and `connect` fails if the server refuses one. From 0.7.7 it works with those it gets. To go back to four:

```dart
final pool = await Smb2Pool.connect(
  host: 'nas.local',
  share: 'Music',
  workers: 4,
);
```

Pools that already set `workers`, `interactiveWorkers` or `pipelined` have as many connections as before.

## What behaves differently

- **Idle connections are checked.** After a minute without calls, the pool asks the server whether it is still there. A dead connection now costs about 5 seconds instead of 30. `idleCheck: Duration.zero` turns this off.
- **Small uploads are written in place.** A new file up to 1 MiB no longer goes through a temporary file. Another program that lists the folder may see it with a size of zero for a moment, but can never open half of it.
- **With `pipelined`, calls may finish in a different order.** If one call depends on another, `await` the first.

Flutter apps can also call `pauseChecks()` when they go to the background and `checkConnections()` when they come back. The [Connection](https://pub.dev/documentation/dart_smb2/latest/topics/Connection-topic.html) guide shows how.

# Migrating to 0.6.0

Your code keeps building. Read on only if you build a command-line tool for 32-bit arm Linux.

## Turn off the Tizen library on 32-bit arm Linux

flutter-tizen builds for Linux too, so a build for 32-bit arm Linux now bundles the library made for Tizen. There is none for other systems there, such as 32-bit Raspberry Pi OS, and the build used to stop with an error. To have that error again, add this to your `pubspec.yaml`:

```yaml
hooks:
  user_defines:
    dart_smb2:
      tizen: false
```

## What behaves differently

`Smb2ErrorType.fromErrno(errno, os: 'tvos')` reads the number as Apple's, as on iOS. It used to read it as Linux's.

# Migrating to 0.5.3

Your code keeps building. You need to act if your app reaches a guest share with a user the server does not know, or if it handles the errors of a watch.

## Connect to guest shares without a user

Some servers accept an unknown user and treat it as a guest. Anyone on the network could fake that answer to turn signing and encryption off, so `connect` now fails with `accessDenied`, as it does on current versions of Windows. To reach a share that allows guests, leave the user out:

```dart
client.connect(host: 'nas.local', share: 'public', user: 'anyone', password: 'x'); // before
client.connect(host: 'nas.local', share: 'public');                                // after
```

## Handle the real errors of a watch

A watch that failed always reported `unknown`. It now reports what happened:

| What happened | Type |
| :--- | :--- |
| The server refuses the watch | `notSupported` |
| The connection was lost. A watch on a pool reconnects by itself | `connection` |
| Someone deleted the watched directory | `notFound` |

## What behaves differently

- **The server must sign the logon.** On SMB 3.1.1, `connect` fails with `accessDenied` if it does not. Samba and Windows both sign it.
- **A watched directory is not locked.** Another client can rename or delete it, which used to fail with `inUse`. After a rename the watch goes on, and its events keep the old path.
- **`deleteFile` on a directory** has the errno `EISDIR` instead of `EPERM`. Its type is still `isADirectory`.

# Migrating to 0.4.0

Your code keeps building. You need to act if it calls `watch()` or `readFileChunked()` on an `Smb2Client`, the synchronous client. Apps that use only `Smb2Pool` have nothing to do.

## Disconnect a client that has watched

Once you have called `watch()`, only `disconnect()` closes the client's connection. Before, an isolate that ended with a watching client took the whole app down with it. Now the app goes on, but the connection stays open until you close it. From 0.5.2 it also closes when the isolate ends:

```dart
final client = Smb2Client()..connect(host: 'nas.local', share: 'Music');
try {
  final watcher = client.watch('Inbox');
  // ...
} finally {
  client.disconnect();
}
```

## What behaves differently

If a file gets shorter while `readFileChunked()` reads it, you now get an `Smb2Exception` of type `io`. The loop used to end early, with part of the file and no error.

# Migrating to 0.3.0

You need to change your code if it still uses a name that 0.2.0 marked as deprecated. If your app builds with 0.2 without deprecation warnings, you will probably have nothing to change.

## Replace the names that are gone

| Before | Now |
| :--- | :--- |
| `Smb2Client.open()` | `Smb2Client()` |
| `client.openFileHandle(path)` | `client.openFile(path)` |
| `client.openFileHandleWrite(path)` | `client.openFileWrite(path)` |
| `client.readHandle(...)` | `client.readFromHandle(...)` |
| `client.writeHandle(...)` | `client.writeToHandle(...)` |
| `client.fsync(handle)` | `client.fsyncHandle(handle)` |
| `client.ftruncate(handle, length)` | `client.ftruncateHandle(handle, length)` |
| `handle.isValid` | `!handle.isClosed` |
| `poolHandle.closed` | `poolHandle.isClosed` |
| `poolHandle.refreshFinalizer()` | Remove the call |
| `pool.listShares(host: ...)` | `Smb2Pool.listSharesOn(host: ...)` |
| `timeoutSeconds: 10` | `timeout: const Duration(seconds: 10)` |
| `isCanceled: () => stopped` | `cancelToken: token`, then `token.cancel()` |
| `isConnectionError` | `isNetworkFailure` |
| `error.errorCode` | `error.errno` |
| `Smb2ErrorType.fileNotFound` | `Smb2ErrorType.notFound` |
| `Smb2ErrorType.classify(message, errno)` | `Smb2ErrorType.fromFailure(message: message, errno: errno)` |

## Check where you pass streamWrite as a function

`Smb2Pool.streamWrite()` returns a `Future<int>` with the bytes written, instead of a `Future<void>`. If you only `await` it, nothing changes. Code that hands it over where a `Future<void> Function()` is expected may need a change.

## What behaves differently

- **The path of a local error.** When `downloadToFile()` cannot write the local file, or `uploadFile()` cannot read it, `Smb2Exception.path` is the local path instead of the remote one.
- **The app is larger.** The library now contains OpenSSL, and takes 1.3 to 3.5 MB for each architecture. If your app shows its licences, add OpenSSL's, which comes with the release as `LICENSE-OpenSSL.txt`.

The new `copy()`, `uploadFile()`, `watch()` and `rename(overwrite: true)` may replace code of your own. The [Files and directories](https://pub.dev/documentation/dart_smb2/latest/topics/Files%20and%20directories-topic.html) guide shows them.

# Migrating to 0.2.0

Every app needs to check its setup. You need to change your code if it downloads files, looks at error types, or uses `Smb2Client`.

## Update your setup

libsmb2 used to come with a Flutter plugin. Now a build hook, a script that Dart runs when it builds your app, downloads it.

- You need Dart 3.10, and Flutter 3.47 in a Flutter app.
- On Android, set `minSdk` to 24 or higher.
- Run `flutter pub get` after the upgrade.
- The first build for each platform needs the network, and so does the first one after `flutter clean`.

If a script of yours looks for the library in the finished app, it is now called `libdart_smb2.so` on Android and Linux, `dart_smb2.dll` on Windows, and `libdart_smb2.framework` on iOS and macOS.

## Pass a path to downloadToFile

```dart
await pool.downloadToFile('Music/song.flac', File(localPath)); // before
await pool.downloadToFile('Music/song.flac', localPath);       // after
```

The file now appears only when the download is complete, so you can remove your own code that used a temporary file.

## Update your error handling

Error types now come from the server's own answer and are the same on every platform.

| Before | Now |
| :--- | :--- |
| `Smb2Exception(message, errno, type)` | `Smb2Exception(message, type: type, errno: errno)` |
| `error.type == Smb2ErrorType.auth` | `error.isAuthError` |
| Catching `Smb2Exception('Read canceled')` | `error.isCancelled` |

A `switch` over `Smb2ErrorType` needs cases for `notEmpty`, `isADirectory`, `inUse`, `notSupported`, `state` and `cancelled`. If you stored an error type by its index or name, do not compare it across versions.

Some failures have another type:

| What happened | Type |
| :--- | :--- |
| The pool or the handle is closed, or the client is not connected | `state` |
| Wrong credentials in `Smb2Pool.connect()` | `auth` |
| The host name does not resolve | `connection` |
| `rmdir()` on a directory that is not empty | `notEmpty` |
| `rmdir()` on a file, which it used to delete | `notADirectory` |
| `deleteFile()` on a directory, which it used to delete if empty | `isADirectory` |
| `truncate()` on a directory | `isADirectory` |
| The server is out of resources | `inUse` |
| The share is read-only | `accessDenied` |
| `Smb2Pool.connect(workers: 0)` | `invalidParam` |

`errno` is `null` when the network failed. Check `isNetworkFailure` or `isNotFound` rather than its value.

## Rename the methods of Smb2Client

`Smb2Client.listShares()` is now static: call it on the class, not on a client. Many other methods took the names that the pool uses. The old ones still work in 0.2 and are gone in 0.3.0, whose chapter above has the full table.

## Update classes that you build or extend

- `Smb2Stat` needs `accessed` and `changed`.
- The public classes are `final`, so wrap them instead of extending them.
- `Smb2PoolHandle` no longer has `worker`, `id` and `markClosed()`.
- `Smb2File` comes only from `Smb2Pool.withFile()`.

## What behaves differently

- **Some calls are not repeated.** After a network failure, `mkdir`, `rmdir`, `deleteFile` and `rename` give you the error, because the server may have done the work already. From 0.6.1 the pool checks that for you.
- **Reads return everything you asked for.** `readFileRange()` and `readFromHandle()` used to stop at the largest read the server allows.
