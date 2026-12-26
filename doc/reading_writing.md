There are several ways to read a file from the share and several to write one. They differ in how much of the file is in memory at once, and in what is left behind if something goes wrong. This page helps you pick one, then shows each of them.

## Which one to use

To read:

| You want to | Use |
| :--- | :--- |
| Save a file on the device | `downloadToFile` |
| Load a small file, such as a cover or a text | `readFile` |
| Use a large file while it arrives, as a player does | `streamFile` |
| Go through a whole file once, to compute its hash | `readChunks` |
| Read one part of a file, such as its header | `readFileRange` |
| Read several parts of the same file | `withFile` |

To write:

| You want to | Use |
| :--- | :--- |
| Send a file from the device | `uploadFile` |
| Save a small piece of data you have in memory | `writeFile` |
| Write data that your app produces or receives bit by bit | `streamWrite` |
| Change or add a few bytes and keep the rest | `writeFileRange` |

If a file is already on the device, or has to end up there, choose `uploadFile` or `downloadToFile`. They use little memory, and never leave half a file under the final name when they fail.

There are also handles, which keep a file open for as long as you like. You need them only when none of the above fits.

## Downloading and uploading

### Downloading a file

```dart
try {
  await pool.downloadToFile(
    'Albums/Night Ferry/01.flac',
    '${dir.path}/01.flac',
    onProgress: (received, total) => showProgress(received / total),
  );
} on Smb2Exception catch (e) {
  showError(e.isNotFound ? 'The file is gone' : e.message);
}
```

The data goes to a temporary file in the same folder, which takes the final name once it is complete. If the download fails or is cancelled, the temporary file is removed and a file that was there before is left alone.

A full disk on the device throws an `Smb2Exception` too, of type `io`, so one `catch` is enough.

`onProgress` is called after each chunk of 4 MiB. On a slow connection the bar then moves in large steps. Pass a smaller `chunkSize`, such as `1024 * 1024`, to make it smoother.

### Uploading a file

```dart
await pool.uploadFile(
  '${dir.path}/01.flac',
  'Backup/01.flac',
  onProgress: (sent, total) => showProgress(sent / total),
);
```

This is the same thing in the other direction. The folder on the share must exist, and a file with the same name is replaced without asking. If the user should decide, pass `overwrite: false`: the upload then fails with `alreadyExists`, and what is on the share stays as it is.

A backup usually keeps the date of the original:

```dart
await pool.uploadFile(
  file.path,
  'Backup/01.flac',
  overwrite: false,
  modified: await file.lastModified(),
);
```

The file has its date as soon as it is complete. The date must be after 1 January 1970, or the upload fails with `invalidParam`: leave `modified` out for a file without a real one. If the connection is lost at the wrong moment, an upload with `overwrite: false` can fail although the file has arrived, because the library cannot tell whether it is yours. And if two devices finish a file of more than 1 MiB under the same name at the same moment, some servers, Samba among them, may keep the last one without an error.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/upload.svg" width="100%" alt="A new file up to 1 MiB takes one round trip. If the path is taken it takes three: the refusal, a temporary file, a rename. A larger one takes CREATE, a WRITE for each chunk of 4 MiB, CLOSE and a rename, with two writes ahead and 8 MiB in memory at most."></picture>

A new file of up to 1 MiB is written directly under its final name, because that is much faster. Nobody can open it before it is complete, but a program that lists the folder may see it with a size of zero for a moment.

## Reading

### Loading a small file

```dart
final cover = await pool.readFile('Albums/Night Ferry/cover.jpg');
final notes = utf8.decode(await pool.readFile('Notes/todo.txt'));
```

`readFile` gives you the whole file in memory. That is fine for images and texts, but not for a film of several gigabytes.

If you connect a pool inside `Isolate.run`, return a copy of what it reads, `Uint8List.fromList(bytes)`. The memory of the original goes away with that isolate.

### Streaming a large file

```dart
await for (final chunk in pool.streamFile('Albums/Night Ferry/01.flac')) {
  await decoder.add(chunk);
}
```

You get the file in chunks of 4 MiB, in order. The first one has 128 KiB at most, so that playback starts sooner, and the second one ends at 960 KiB. If you need the position of a chunk, add up the lengths of those before it. The stream reads a little ahead of you, so the next chunk is usually there when you ask for it. If your code is slower than the network, the stream waits, and memory does not fill up.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/stream.svg" width="100%" alt="streamFile gives a first chunk of 128 KiB and a second one of 832 KiB, then reads two of 4 MiB ahead of your listener: 12 MiB in memory at most, or 8 MiB on a pool of one worker that is not pipelined, which keeps one ahead. In the example the listener takes 150 ms over chunk 3, and no new read is sent until it is done."></picture>

To begin in the middle, for example when the user seeks, pass `start`. With `end` as well, you get only that range, which is what you need to answer an HTTP range request:

```dart
final part = pool.streamFile(path, start: 8000000, end: 9000000);
```

`end` is not included, so this example gives one million bytes. An HTTP `Range` header includes its last byte, so pass that number plus one. Leaving the loop or cancelling the subscription closes the file.

### Reading a file without keeping it

`readChunks` reads a whole file and shows you each part once. It is the lightest way to compute a hash or to send a file somewhere else, because no copy of the bytes is made for you:

```dart
await pool.readChunks('Albums/Night Ferry/01.flac', (chunk) {
  hash.add(chunk);
});
```

The bytes are yours only until your function returns. If it returns a `Future`, until that completes. Copy what you want to keep.

The `add` of a web request keeps the bytes and sends them later, so return the future of `flush`, which completes when they are gone:

```dart
await pool.readChunks('Albums/Night Ferry/01.flac', (chunk) {
  request.add(chunk);
  return request.flush();
});
```

### Reading a part of a file

```dart
final header = await pool.readFileRange(
  'Albums/Night Ferry/01.flac',
  length: 64 * 1024,
);
```

Pass `offset` to begin somewhere else. You get exactly `length` bytes, unless the file ends first.

This is the quickest way to read one part, but each call opens the file again. For several parts, `withFile` opens it once and closes it for you, also when your code throws:

```dart
final (header, tag) = await pool.withFile('Albums/Night Ferry/01.mp3', (
  file,
) async {
  final header = await file.read(length: 10);
  final tag = await file.read(offset: max(0, file.size - 128), length: 128);
  return (header, tag);
});
```

Opening the file also gives its size, so `file.size` costs nothing. The first 16 KiB come with it, so reading them costs nothing either: the header of a file takes one round trip. Pass `head` to get more or less of the beginning, or `head: 0` for a file that another program is still writing.

`withFile` returns as soon as your code is done, and the server closes the file a moment later.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/trip.svg" width="100%" alt="Messages between your app and the share. readFileRange, and readFile up to 960 KiB, open, read and close in one round trip. readFile takes two up to 1920 KiB and four or more for a larger file. A handle takes one each for CREATE, READ and CLOSE."></picture>

## Writing

### Saving a small file

```dart
await pool.writeFile('Notes/todo.txt', utf8.encode('buy milk\n'));
```

The file is created if it does not exist, and replaced if it does. Use `writeFile` for small data. The bytes are copied before they are sent, and a very large list would make your UI miss frames.

### Writing data as it comes

`streamWrite` takes a stream, so the whole file never has to be in memory. Here a web download goes to the share without touching the disk of the device:

```dart
final response = await request.close();
if (response.statusCode != 200) {
  throw HttpException('The download failed: ${response.statusCode}');
}

await pool.streamWrite(
  'Podcasts/episode-42.mp3',
  response.map(Uint8List.fromList),
  length: response.contentLength,
  onProgress: (sent, total) {
    if (total > 0) showProgress(sent / total);
  },
);
```

`length` is only there for the progress. If you leave it out, `total` is -1.

Each piece of the stream is sent on its own, so many tiny pieces make a slow upload. The pieces of a web download are usually small. If yours are only a few kilobytes, gather them into larger ones of a megabyte or more.

### Changing part of a file

`writeFileRange` writes at a position and leaves the rest of the file as it is. To add a line at the end of a log, write at its current size:

```dart
final end = await pool.fileSize('Logs/app.log');
await pool.writeFileRange('Logs/app.log', utf8.encode('started\n'), offset: end);
```

This is safe when your app is the only one that writes the file. If two programs do it at the same moment, one line can overwrite the other. To make a file shorter, use `pool.truncate(path, length)`.

### Replacing a file that others read

`writeFile` and `streamWrite` empty the file first and then fill it. Someone who opens it in the meantime finds only a part, and if the write is interrupted, that part is all that remains.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/replace.svg" width="100%" alt="Size at the path over time, for 28.0 MB replaced by 31.4 MB. With downloadToFile, uploadFile and copy it stays at 28.0 while a .part- file grows, and a rename brings 31.4 in one step. With writeFile and streamWrite it drops to 0 and grows again, so a reader can find part of it."></picture>

When this matters, write under another name and rename at the end. This is what `uploadFile` does for you:

```dart
Future<void> saveSafely(String path, Uint8List data) async {
  final temporary = '$path.new';
  try {
    await pool.writeFile(temporary, data);
    await pool.rename(temporary, path, overwrite: true);
  } catch (_) {
    await pool.deleteFile(temporary).catchError((Object _) {});
    rethrow;
  }
}
```

If two apps may save the same file at once, give each a temporary name of its own.

## Keeping a file open

A handle is an open file that you close yourself. Use one when the reads are spread over time, such as in a player that asks for a different part each time the user seeks:

```dart
class TrackSource {
  TrackSource._(this._handle);

  final Smb2PoolHandle _handle;

  static Future<TrackSource> open(Smb2Pool pool, String path) async =>
      TrackSource._(await pool.openFile(path));

  int get size => _handle.size!;

  Future<Uint8List> read(int offset, int length) =>
      _handle.read(offset: offset, length: length);

  Future<void> close() => _handle.close();
}
```

`size` is known for every handle opened for reading. Always close the handle when you are done, because an open file can stop others from renaming or deleting it. A handle survives a lost connection: the pool opens the file again before the next read, on another connection if need be. If another file has taken its place, the read fails with `io`.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/handle.svg" width="100%" alt="openFile gives a handle and its size, reads run in order on the worker that opened it, and close completes when the server has closed the file. If the line is lost the worker is replaced, or another one reads, the file is opened again by its path, once for every waiting call, and the read repeated at its offset. If another file has taken its place, the call fails with io."></picture>

To write through a handle, open it with `openFileWrite`:

```dart
final log = await pool.openFileWrite('Logs/session.log', truncate: true);
var position = 0;
try {
  await for (final line in lines) {
    final data = utf8.encode('$line\n');
    await log.write(data, offset: position);
    position += data.length;
  }
  await pool.fsyncHandle(log);
} finally {
  await log.close();
}
```

You say where each write goes, so keep count of the position. `truncate: true` empties the file when it opens. Without it, the old content stays until you write over it. `fsyncHandle` asks the server to put everything on its disk before you go on, which is worth it only for data that must survive a power cut.

[Errors and cancellation](https://pub.dev/documentation/dart_smb2/latest/topics/Errors%20and%20cancellation-topic.html) explains how to stop a transfer, and what happens to one when the connection drops.
