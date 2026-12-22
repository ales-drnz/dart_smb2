Read and write files whole, by range or through handles, and stream them to and from the share.

## Reading

### Whole files and ranges

```dart
final cover = await pool.readFile('Album/cover.jpg');
final header = await pool.readFileRange(
  'Album/01 - Intro.flac',
  length: 64 * 1024,
);
```

A range returns fewer bytes than asked only when the file ends first. Reads larger than what the server accepts in one request are split for you.

Each takes as few round trips as it can: a file or a range that one request carries is opened, read and closed in that request. A larger file takes a second request for the rest, and past that the second request opens the file with its next part and the rest is read through that handle.

### A file open for several reads

`withFile` opens a file once, hands it to your callback and closes it on every exit path.

```dart
final tag = await pool.withFile('Album/01 - Intro.flac', (file) async {
  final head = await file.read(length: 10);
  final tail = await file.read(offset: file.size - 128, length: 128);
  return (head, tail);
});
```

Pass `knownSize` when a listing already gave the size: the open then skips the size request.

### Handles

For files that stay open across calls, open a handle and close it yourself. A handle opened for reading knows the size of its file from the reply to the open.

```dart
final handle = await pool.openFile('Album/01 - Intro.flac');
try {
  final first = await handle.read(length: 4096);
  final last = await handle.read(offset: handle.size! - 4096, length: 4096);
} finally {
  await handle.close();
}
```

`read`, `write` and `close` are the pool's `readFromHandle`, `writeToHandle` and `closeHandle`.

A handle stays on the worker that opened it. If that worker reconnects, the handle is opened again before its next call. Closing a handle twice does nothing. Any other use of a closed handle throws a `state` error. A handle dropped without being closed is closed when it is garbage collected.

## Streaming and downloads

<img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/diagrams/streaming.png" width="100%" alt="Reading a file in chunks: a loop of readFromHandle after openFile leaves the worker idle while you handle each chunk, while streamFile's open brings the first chunk and the next reads are kept queued, so the same chunks arrive sooner; downloadToFile reads the same way into a temporary file it renames at the end">

### Streaming a file

```dart
final stream = pool.streamFile(
  'Album/01 - Intro.flac',
  onProgress: (received, total) => print('$received / $total'),
);
await for (final chunk in stream) {
  print('${chunk.length} bytes');
}
```

`start` and `end` stream a part of the file, from a seek of a player for example: `pool.streamFile(path, start: offset)`. The open brings the first chunk, or its first part, in the same request.

The stream keeps one file handle open and keeps the next two chunks on their way while you handle the current one, or the next one when the pool has a single worker that is not pipelined. It waits while its listener is paused, so at most three chunks (4 MiB each by default, see `chunkSize`) are in memory. Cancelling the subscription or the token closes the handle.

### Downloading to disk

```dart
final written = await pool.downloadToFile(
  'Album/01 - Intro.flac',
  '/storage/music/01 - Intro.flac',
  onProgress: (received, total) => print('${received * 100 ~/ total}%'),
);
```

The data goes to a temporary file next to the destination as it arrives, at the pace the disk takes it, and is renamed to the destination only once complete. A failure or a cancellation removes the temporary file and leaves the destination as it was.

## Writing

### Whole files and ranges

```dart
await pool.writeFile('Notes/todo.txt', utf8.encode('buy milk\n'));
await pool.writeFileRange('Notes/todo.txt', utf8.encode('eggs\n'), offset: 9);
```

`writeFile` replaces the file, creating it if needed. `writeFileRange` writes at an offset and leaves the rest of the file as it is. The data is copied into a native buffer in the calling isolate: for large writes from the UI isolate, prefer `streamWrite`.

### Streaming a write

```dart
final upload = File('/storage/music/01 - Intro.flac')
    .openRead()
    .map(Uint8List.fromList);
await pool.streamWrite('Backup/01 - Intro.flac', upload);
```

The chunks go through one handle, each at its own offset, so two at most are in memory at a time and a reconnect repeats just the chunk that failed. `onProgress` gets the bytes the server has taken after each chunk and the `length` you pass, or -1 without one:

```dart
final file = File('/storage/music/01 - Intro.flac');
await pool.streamWrite(
  'Backup/01 - Intro.flac',
  file.openRead().map(Uint8List.fromList),
  length: await file.length(),
  onProgress: (sent, total) => print('${sent * 100 ~/ total}%'),
);
```

### Uploading a file

```dart
final sent = await pool.uploadFile(
  '/storage/music/01 - Intro.flac',
  'Backup/01 - Intro.flac',
  onProgress: (sent, total) => print('${sent * 100 ~/ total}%'),
);
```

The counterpart of `downloadToFile`: the file is read in chunks of `chunkSize` and written to a temporary file next to the destination, which replaces the destination only once complete (a rename with `overwrite`), so readers of the destination never see half a file. A failure or a cancellation removes the temporary file and leaves the destination as it was.

A new file of up to 1 MiB goes straight to its path, in one request: nobody can open it before it is whole, but a listing may show it empty for an instant. If another program picks up files as they appear, have it open them, not look at their size. When the connection is lost, or does not answer, the call may fail and the whole file be there.

### Write handles

```dart
final out = await pool.openFileWrite('Backup/log.bin', truncate: true);
try {
  await pool.writeToHandle(out, Uint8List.fromList([1, 2, 3]));
  await pool.writeToHandle(out, Uint8List.fromList([4]), offset: 3);
  await pool.fsyncHandle(out);
} finally {
  await pool.closeHandle(out);
}
```

`ftruncateHandle` cuts or extends the file of a handle.
