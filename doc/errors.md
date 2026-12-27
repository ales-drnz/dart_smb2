Every failure in this package is an `Smb2Exception`, and it tells you what went wrong in a form that your code can check. This page shows how to turn it into the right message, how to cancel a call, and what the pool does by itself when the connection drops.

## Handling a failure

```dart
Future<void> openFolder(String path) async {
  try {
    showEntries(await pool.listDirectory(path));
  } on Smb2Exception catch (e) {
    if (e.isCancelled) return; // the user has moved on
    if (e.isNotFound) {
      showError('This folder no longer exists');
    } else if (e.isNetworkFailure) {
      showError('The server does not answer', onRetry: () => openFolder(path));
    } else if (e.type == Smb2ErrorType.accessDenied) {
      showError('You are not allowed to open this folder');
    } else {
      showError(e.message);
    }
  }
}
```

Most screens need no more than this. The questions such as `isNotFound` cover the common cases, and `e.type` gives you the exact kind.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/types.svg" width="100%" alt="The 17 values of Smb2ErrorType, what each means, and the five questions of Smb2Exception. isNetworkFailure: connection, timeout. isTransient: those two and inUse. isAuthError: auth. isNotFound: notFound. isCancelled: cancelled. The other eleven answer to none."></picture>

These are the other types that an app often has something to say about:

| Type | What to do |
| :--- | :--- |
| `alreadyExists` | Ask the user whether to replace the file, then call again with `overwrite: true` if the method has it |
| `inUse` | Another program has the file open, or the server is overloaded. Try again later |
| `diskFull` | The share is full, or the user has reached their quota |
| `io` | Reading or writing failed. In a download it can also mean that the device is full |
| `state` | A mistake in the app: the pool or the handle was already closed |

`isTransient` is `true` for the failures that may pass on their own, which are the network ones and `inUse`. It is the one to check before you schedule another attempt.

For a log or a bug report, print the whole exception. It includes the path and the code that the server sent.

## Cancelling

Give the call a token, and cancel the token when the user no longer wants the result:

```dart
final token = Smb2CancelToken();
cancelButton.onPressed = token.cancel;

try {
  await pool.downloadToFile(
    'Films/holiday.mkv',
    '${dir.path}/holiday.mkv',
    cancelToken: token,
  );
  showMessage('Saved');
} on Smb2Exception catch (e) {
  if (!e.isCancelled) showError(e.message);
}
```

The cancelled call throws an exception of type `cancelled`. It is not an error to show, so check `isCancelled` first.

One token can serve many calls. If a screen starts a listing and ten covers, give them all the same token and cancel it when the user leaves. A token works only once, so create a new one for the next screen.

Nearly every method of the pool takes a `cancelToken`. The exceptions are `closeHandle`, `disconnect` and `pauseChecks`.

### What is left after a cancel

A cancelled read leaves nothing to clean up, and neither do `downloadToFile`, `uploadFile` and `copy`, which remove their temporary file.

`writeFile`, `writeFileRange` and `streamWrite` write straight to the file, so it may contain only part of the new data. Short changes such as `rename` and `deleteFile` cannot be stopped once the server has them. The call returns at once, but the change may still happen.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/cancel.svg" width="100%" alt="What a cancel does to the request on the share. In the queue: never sent. A read, a listing or a stat: interrupted. writeFile: stops between two requests. mkdir, rmdir, rename and deleteFile: run to their end, and the next change of that path waits for them up to 5 seconds."></picture>

An upload or a copy of a small file can also finish before the cancel reaches it. The call then succeeds as usual, and the file is on the share.

## When the connection drops

The pool opens the connection again and, where it is safe, repeats the call that was cut off. When the server can be reached again at once, your code sees a call that took longer, and no error. You do not need to write a loop that tries again.

Downloads, streams and reads through a handle also wait for the network to return, for up to 30 seconds, and then go on from where they were. You can change that time with `resumeWithin` when you connect. Other calls, such as `stat`, `listDirectory` and uploads, fail after the first new attempt, so your app can tell the user.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/reconnect.svg" width="100%" alt="When a line is lost one new worker logs in for all its calls, which are repeated once when safe, and idle workers are checked. If the network fails or the share is missing the pool tries again after 1, 2, 4, 8, 16 and then every 32 seconds; if the server refuses the login, once every 5 minutes for the whole pool. A download, a stream or a read through a handle waits up to 30 seconds for the network."></picture>

If a network failure does reach your code, the pool could not get through this time. Keep the pool, because it goes on trying. Show the user a message, and when they ask to try again, repeat the call. You can also have the pool try at once, for example when the device is back on Wi-Fi:

```dart
await pool.checkConnections();
await openFolder(currentPath);
```

A NAS that has just started may answer before its shares are ready. The pool then tries again after 1, 2, 4 and up to 32 seconds, as it does for the network.

The case that a new attempt does not solve is a password that has changed. A pool keeps the user name and password it was created with. When a call fails with `isAuthError`, ask for the password again, disconnect the old pool and connect a new one.

### Calls that change the share

Reading twice does no harm, but deleting or renaming twice could. After a reconnect the pool therefore looks at the share before it repeats such a call.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/repeat.svg" width="100%" alt="After a reconnect, reads, listings, stat and writes at an offset are repeated once. mkdir, rmdir, deleteFile and rename look at the share first: done already, or sent again once. link and symlink are not repeated: the error reaches you, unless the worker was already dead."></picture>

Sometimes it cannot tell what happened, and you get the network failure instead. The change may then have been made or not. Look at the share, by listing the folder again, before you repeat the call yourself.

### Files that were open

Streams, uploads, downloads and handles go on from where they were. The pool opens the file again by its path, and checks that it is still the same file. If someone has put another one in its place meanwhile, the call fails with `io` instead of going on in the wrong file. Start again to read the new one.

A file that has grown is still the same file, and so is one that a program has written over without replacing it. A file that was deleted and made again can pass for the old one too, when the server gives it the same id and it is larger, or when you are writing to it. When others may do that while you read, compare `size` and `modified` from `pool.stat` before and after.

A write does not create the file again if someone has removed it. It fails with `notFound`.
