Cancel calls, branch on the type of a failure and see what the pool does when a connection drops.

## Cancellation

Every call on a connected pool takes an `Smb2CancelToken`, except `closeHandle` and `disconnect`. A cancelled call throws an `Smb2Exception` of type `cancelled` at once, also while it waits for a reconnect. A call cancelled while it waits for its worker is never sent. On a sync worker, a read, write, listing, stat or open for reading in progress is interrupted, and the connection stays up: a cancelled `writeFile` or `writeFileRange` may leave part of its data written, as a dropped connection would. `uploadFile` writes to a temporary file and renames it into place only when complete, so a cancelled upload leaves the destination as it was. A change of the tree (`rename`, `deleteFile`, `mkdir`, `rmdir`) and a close run to their end. On a pipelined worker, a request already sent finishes on the server and its result is dropped. A file a cancelled call opened is closed.

```dart
final token = Smb2CancelToken();
final download = pool.downloadToFile(
  'Album/01 - Intro.flac',
  '/tmp/intro.flac',
  cancelToken: token,
);

// The user pressed stop:
token.cancel();

try {
  await download;
} on Smb2Exception catch (e) {
  if (!e.isCancelled) rethrow;
}
```

One token cancels any number of calls, once. Make a new token for the next page, folder or download.

## Error types

Every failure is an `Smb2Exception`. Its `type` comes from the NT status the server answered with, from the errno libsmb2 reported, or from a transport failure, and reads the same on every platform.

| Type | Meaning |
| :--- | :--- |
| `connection` | The connection failed or was lost, the host name does not resolve, or the server dropped the session or a handle |
| `timeout` | The server did not answer within the timeout |
| `auth` | Wrong credentials, or the account cannot log on |
| `notFound` | The path or the share does not exist |
| `accessDenied` | No permission for the operation |
| `notADirectory`, `isADirectory` | A file where a directory was expected, or the opposite |
| `alreadyExists`, `notEmpty` | The target exists; the directory has entries |
| `inUse` | Another client holds the file open or locked, or the server is out of resources for the moment |
| `diskFull` | Out of space or over quota |
| `io`, `invalidParam`, `notSupported` | A read or write failure, a bad argument, an unsupported operation, or a libsmb2 of another release than the one the package pins |
| `state` | Closed pool, closed handle, client not connected |
| `cancelled` | Cancelled through an `Smb2CancelToken` |
| `unknown` | Anything else |

The predicates group them the way dart_plex and dart_jellyfin do:

```dart
try {
  await pool.listDirectory('Album');
} on Smb2Exception catch (e) {
  if (e.isAuthError) {
    print('ask for the password again');
  } else if (e.isNotFound) {
    print('gone');
  } else if (e.isTransient) {
    print('try again later');
  } else if (!e.isCancelled) {
    print('${e.type.name}: ${e.message}');
  }
}
```

`isNetworkFailure` covers `connection` and `timeout`, and `isTransient` adds `inUse`. `ntStatus` and `errno` keep the raw codes.

## Reconnects

<img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/diagrams/reconnect.png" width="100%" alt="A reconnect: the worker loses the connection, the pool spawns and connects a new worker and sends the call again, and the result reaches your code">

When a call fails with a network failure, the pool replaces the worker with a new connection. It does so once, however many calls saw it fail, and repeats the call when repeating cannot change the outcome: reads, listings, metadata, writes at an offset, whole-file writes, truncates and timestamps.

`mkdir`, `rmdir`, `deleteFile` and `rename` are not repeated blindly, because the server may have done them before the connection dropped. Once the worker has reconnected, the pool looks at the share: when the change is there the call succeeds, when it is not the call is sent again, once, and when it cannot tell (a rename that only changes the case of a name) the error reaches you. `link` and `symlink` are not repeated: their error reaches you, and the next call uses the new connection. The recursive `mkdir` and `rmdir` are repeated: a directory already made, or an entry already gone, is not a failure for them.

Open handles are reopened on the new worker before their next call. While a worker cannot reconnect, the others take its calls and it keeps trying in the background. After a refused login it tries once every 5 minutes.
