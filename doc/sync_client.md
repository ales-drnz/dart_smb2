`Smb2Client` does the same work as `Smb2Pool`, but without futures: each call blocks until the server has answered. Most apps should use the pool and can skip this page. The client is for command-line tools and scripts, and for code that already runs in an isolate of its own.

## In a script

```dart
void main() {
  final client = Smb2Client();
  try {
    client.connect(
      host: 'nas.local',
      share: 'Music',
      user: 'alice',
      password: 'secret',
    );
    for (final entry in client.listDirectory('Albums')) {
      print(entry.name);
    }
  } on Smb2Exception catch (e) {
    print('Failed: ${e.message}');
  } finally {
    client.disconnect();
  }
}
```

`connect` takes the same host, share, credentials and protection settings as the pool, and the errors are the same `Smb2Exception`. Always finish with `disconnect`, which closes the files that are still open and logs off. It does nothing if the client never connected.

## In an app

Never call the client from the isolate that draws your UI, because the app would freeze until the server answers. Put the whole job in `Isolate.run`, from connecting to disconnecting:

```dart
final albumCount = await Isolate.run(() {
  final client = Smb2Client();
  try {
    client.connect(
      host: 'nas.local',
      share: 'Music',
      user: 'alice',
      password: 'secret',
    );
    return client.listDirectory('Albums').where((e) => e.isDirectory).length;
  } finally {
    client.disconnect();
  }
});
```

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/sync.svg" width="100%" alt="Smb2Client blocks its isolate for the whole of connect, listDirectory and disconnect. Run in Isolate.run, the UI isolate goes on drawing its frames and gets the result at the end. In the example the three calls take 225 ms. The calls take no token; timeout is 30 seconds by default."></picture>

A client belongs to the isolate that created it, so return the results and not the client.

## What the client does not do

The client is a single connection, and leaves to you some things that the pool takes care of:

- **It does not reconnect.** After a network failure, call `connect` again and repeat what you were doing.
- **It cannot be cancelled.** A call ends when the server answers or the `timeout` runs out. An answer that is still arriving is waited for.
- **It has only the basic calls.** There is no `uploadFile`, `downloadToFile`, `copy` or `copyTree`, and `mkdir` and `rmdir` work on one folder at a time.

If you need any of these, use a pool. It works in a script too.

## Large files

`readFile` loads the whole file in memory. For a large one, `readFileChunked` gives you a piece at a time, 1 MiB each unless you pass another `chunkSize`:

```dart
final output = File('holiday.mkv').openSync(mode: FileMode.write);
try {
  for (final chunk in client.readFileChunked('Films/holiday.mkv')) {
    output.writeFromSync(chunk);
  }
} finally {
  output.closeSync();
}
```

Let the loop reach the end. If you leave it with a `break`, the file on the share stays open until you disconnect. To read only a part, use `readFileRange`.

`writeFileChunked` does the opposite, and takes the pieces from any `Iterable<Uint8List>`. As with the pool's `streamWrite`, the file on the share is emptied first, so an interrupted write leaves only a part.

## Watching a folder

`watch` returns an `Smb2Watcher`, and you ask it for the changes whenever you are ready:

```dart
final watcher = client.watch('Inbox');
try {
  while (true) {
    for (final event in watcher.next()) {
      print('${event.action.name} ${event.path}');
    }
  }
} finally {
  watcher.close();
}
```

`next` waits until something changes. Nothing is lost while your code deals with the last changes, because the watcher keeps the new ones for the next call. If an event is `overflow`, there were too many changes to report, and you have to list the folder again.

With a `timeout`, `next` gives up after a while so that you can do something else in between:

```dart
final events = watcher.next(timeout: const Duration(seconds: 5));
```

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/next.svg" width="100%" alt="Smb2Watcher.next waits until something changes, here for 4 seconds, and returns the changes. With a timeout of 5 seconds and no change it returns an empty list. With Duration.zero it does not wait and returns what has arrived already. After close it throws state."></picture>

An isolate that waits in `next` cannot receive messages, so you cannot tell it to stop from outside. In an app, use `pool.watch` instead, which gives you a stream that you can cancel.

After using `watch`, be sure to call `disconnect` before the isolate ends. Otherwise its connection is never freed.
