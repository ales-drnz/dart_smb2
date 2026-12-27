This page shows how to browse a share and keep it in order: list folders, look up a file, create, rename, copy and delete, and notice when something changes. For what is inside the files, go to [Reading and writing](https://pub.dev/documentation/dart_smb2/latest/topics/Reading%20and%20writing-topic.html).

The examples use a connected `pool`, as in the [Connection](https://pub.dev/documentation/dart_smb2/latest/topics/Connection-topic.html) guide. All paths start from the share, without a leading slash.

## Listing a folder

```dart
final entries = await pool.listDirectory('Albums/Night Ferry');
entries.sort((a, b) => a.name.compareTo(b.name));

for (final entry in entries) {
  if (entry.isDirectory) {
    print('${entry.name}/');
  } else {
    print('${entry.name}, ${entry.size} bytes, ${entry.stat.modified}');
  }
}
```

The entries come in the order the server gives them, so sort them before you show them. Each one already has its type, size and dates, and you do not need another call per file.

`entry.name` is only the name. To open the entry, put the folder in front of it: `'Albums/Night Ferry/${entry.name}'`.

Hidden files are in the list too. To leave them out, skip the entries with `entry.stat.isHidden` and those whose name begins with a dot, which not every server marks as hidden.

### Everything below a folder

To scan a whole library, use `streamDirectory` with `recursive: true`:

```dart
final tracks = <String>[];

await for (final entry in pool.streamDirectory('Albums', recursive: true)) {
  if (entry.isFile && entry.name.endsWith('.flac')) {
    tracks.add('Albums/${entry.name}');
  }
}
```

The entries arrive while the scan goes on, so you can show the first albums before the last ones are found. Here `entry.name` is the path below the folder you asked for, such as `Night Ferry/01.flac`. To stop the scan early, leave the loop or cancel the subscription.

A folder that you are not allowed to read ends the scan with an error. To go on without it, pass `onError`, which gets the path of each folder that was left out:

```dart
final skipped = <String>[];

await for (final entry in pool.streamDirectory(
  'Albums',
  recursive: true,
  onError: (path, error) => skipped.add(path),
)) {
  index(entry);
}
```

A lost connection still ends the scan, so a folder is never missing without a reason.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/list.svg" width="100%" alt="listDirectory lists a small directory in one round trip, a larger one with 2 queries in five, and gives name, type, size and times of each entry. streamDirectory with recursive: true keeps 4 listings going: while Album 1 is yielded, Albums 2 to 4 are listed ahead, 5 and 6 wait."></picture>

## Looking up one file

```dart
final stat = await pool.stat('Albums/Night Ferry/01.flac');
print('${stat.size} bytes, changed on ${stat.modified.toLocal()}');

if (await pool.exists('Albums/Night Ferry/cover.jpg')) {
  showCover();
}
```

`stat` gives the same details as a listing. Its dates are in UTC, so convert them before you show them. If there is nothing at the path, `stat` throws an exception of type `notFound`.

`exists` returns `false` only when the server says that the path is missing. If the server cannot be reached, it throws, so a lost connection never looks like a deleted file.

## Creating, renaming and deleting

```dart
await pool.mkdir('Backup');
await pool.rename('Notes/draft.txt', 'Backup/notes.txt');
await pool.deleteFile('Backup/notes.txt');
await pool.rmdir('Backup');
```

`rename` also moves a file or a folder to another place on the same share. `deleteFile` is for files and `rmdir` for empty folders. Used on the wrong kind they fail with `isADirectory` or `notADirectory`, and `rmdir` on a folder that still has something in it fails with `notEmpty`.

If the new name is taken, `rename` fails with `alreadyExists`. To replace the file that is there, ask for it:

```dart
await pool.rename('Notes/todo.new', 'Notes/todo.txt', overwrite: true);
```

The replacement happens in one step, so other people on the share see either the old file or the new one. It works for files only, and not while another program holds the old file open.

### Whole folder trees

```dart
await pool.mkdir('Backup/2026/11', recursive: true);
await pool.rmdir('Backup/2025', recursive: true);
```

The first call creates whatever part of the path is missing, and does not mind if all of it is there already. The second deletes the folder with everything in it, so ask the user first. If it meets a file that it cannot delete, it stops and throws, and what it has already deleted is gone.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/tree.svg" width="100%" alt="mkdir with recursive finds Music, the deepest directory that exists, then makes Live and 2026 in it. rmdir with recursive lists the tree, then deletes the files first, 2026 next and Live last, up to 64 a batch. It refuses the share root and a link shown as a directory."></picture>

## Copying

```dart
await pool.copy(
  'Albums/Night Ferry/01.flac',
  'Backup/01.flac',
  onProgress: (copied, total) => showProgress(copied / total),
);
```

Most servers can copy a file by themselves. The data then does not pass through your app, and a large file copies quickly even over a slow connection. When the server cannot do it, the pool reads the file and writes it back, and your code stays the same.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/copy.svg" width="100%" alt="The server copies up to 16 chunks of 1 MiB for each request, to a temporary file that is then renamed. If it cannot, your app reads and writes the data in chunks of 4 MiB. Of a 48 MiB file nothing crosses the network in the first case, 96 MiB in the second."></picture>

If the destination exists, `copy` fails with `alreadyExists`. Pass `overwrite: true` to replace it. The old file stays until the new one is complete, so a copy that fails or is cancelled does no harm. One exception: a file of up to 1 MiB may be in place already when `onProgress` throws, or when you cancel and the server has stopped answering.

For a folder, use `copyTree`:

```dart
await pool.copyTree(
  'Albums/Night Ferry',
  'Backup/Night Ferry',
  onProgress: (copied, total) => showProgress(total == 0 ? 1 : copied / total),
);
```

If the destination folder exists, the copy is merged into it. A copy that stops halfway leaves the files that it has finished. Run it again with `overwrite: true` to complete it.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/many.svg" width="100%" alt="copyTree lists the whole tree, makes the directories from the top down, then copies. 200 small files to a new directory go as four batches of 50, one for each transfer worker. On a link of 20 ms that takes a third of a second, against 17 seconds one at a time."></picture>

## Watching a folder

A watch tells you when anyone changes a folder, so a file browser can stay up to date without listing it again and again:

```dart
Timer? pending;

final watch = pool.watch('Inbox').listen(
  (event) {
    print('${event.action.name} ${event.path}');
    pending?.cancel();
    pending = Timer(const Duration(milliseconds: 500), reloadFolder);
  },
  onError: (Object error) => showError('The folder is no longer available'),
);

// When the user leaves the folder:
pending?.cancel();
await watch.cancel();
```

One change can arrive as several events, for example while a large file is being written. That is why the example waits for half a second of quiet before it lists the folder again.

You can also act on the single events. A rename arrives as two, `renamedFrom` with the old name and then `renamedTo` with the new one. If you do this, also handle `overflow`: some changes were lost, and you have to list the folder again.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/watch.svg" width="100%" alt="A watch has its own isolate and connection. CHANGE_NOTIFY waits on the share, and each change comes to your app as an Smb2ChangeEvent with one of nine actions. After a lost line it tries again at 1, 3, 7, 15, 31 and 63 seconds, then sends overflow: list the directory again."></picture>

Pass `recursive: true` to watch everything below the folder too. Each watch opens a connection of its own, which counts if your server limits them. After a lost connection the watch reconnects by itself. The stream ends with an error if the watch cannot start at all, or if the folder is deleted.

## Free space

```dart
final space = await pool.statvfs('');

if (space.availableSize < await File(localPath).length()) {
  showError('There is not enough space on the share');
}
```

`availableSize` is what your user may still write. `freeSize` and `totalSize` describe the disk as a whole.

## Changing the date of a file

A file you upload gets the date of the upload, unless you pass `modified` to `uploadFile`. To change the date of a file that is already on the share:

```dart
await pool.setFileTimes(
  'Backup/01.flac',
  modified: await File(localPath).lastModified(),
);
```

If you wrote the file through a handle, close the handle first, because the server changes the date again when the file closes.

## Links

A hard link is a second name for the same file. A symbolic link is a small entry that points to another path. You can create both, if the server allows it:

```dart
await pool.link('Albums/Night Ferry/01.flac', 'Favourites/01.flac');
await pool.symlink('../Albums', 'Shortcuts/Albums', directory: true);
```

The path a symbolic link points to starts from the folder of the link. In a listing such a link has the type `Smb2FileType.link`. `streamDirectory` does not enter it, and `copyTree` skips it.

Be careful with symbolic links on Samba, the server used by Linux and most NAS devices:

- To give one a new name, delete it and create it again. `rename` can leave an empty file in its place.
- A link to a folder that was made on the server itself looks like an ordinary folder. `rmdir` with `recursive: true` refuses a tree that contains one, with `notSupported`, before it deletes anything. Remove the link on the server first.

The reference of [rmdir](https://pub.dev/documentation/dart_smb2/latest/dart_smb2/Smb2Pool/rmdir.html) and [streamDirectory](https://pub.dev/documentation/dart_smb2/latest/dart_smb2/Smb2Pool/streamDirectory.html) explains how such links are recognised.
