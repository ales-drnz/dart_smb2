// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Which file a handle is on, for the pool to tell after a reconnect that a
/// path still leads to it.
library;

import 'package:meta/meta.dart';

/// Which file a handle is on, as the reply to its open said.
///
/// The times are the server's own units, which only compare.
@internal
final class FileIdentity {
  /// The id of the file on the server's disk; 0 when it does not tell.
  final int diskId;

  /// The id of the volume [diskId] is of, which does not outlast a mount.
  final int volumeId;

  /// When the file was created; 0 when the server does not tell.
  final int created;

  /// When the file was last written.
  final int written;

  /// The size of the file in bytes.
  final int size;

  /// The identity of a file of [size] bytes.
  const FileIdentity({
    required this.diskId,
    required this.volumeId,
    required this.created,
    required this.written,
    required this.size,
  });

  /// Whether [again], what a later open of the same path found, is this
  /// file.
  ///
  /// The same id is the same file, though it has grown; but a disk may give
  /// the id of a deleted file to the next one. That one has another
  /// creation time, which alone proves nothing: Samba makes up the time of a
  /// file it did not create from its other times, so it moves as the file is
  /// read or written. It counts when the content changed and did not grow,
  /// and not when [writing], as the writes change all of these.
  ///
  /// The volume does not count: Samba gives it the number of the device,
  /// which changes when the disk is mounted again.
  ///
  /// Another id is another file, unless its times and size are the same: a
  /// server whose ids do not last (some network and union file systems make
  /// them up) still opens the same file. Without ids the date and the size
  /// tell, or when [writing] the creation alone.
  bool isStill(FileIdentity again, {required bool writing}) {
    final unchanged = written == again.written && size == again.size;
    if (diskId == 0 || again.diskId == 0) {
      return writing ? created == again.created : unchanged;
    }
    if (diskId != again.diskId) {
      return created == again.created && unchanged;
    }
    return writing ||
        unchanged ||
        created == again.created ||
        again.size > size;
  }
}

/// A file a worker opened: the id it keeps it under, and which file it is.
@internal
final class Opened {
  /// The worker's id of the handle.
  final int id;

  /// Which file it is.
  final FileIdentity identity;

  /// The file kept as [id].
  const Opened(this.id, this.identity);

  /// The size of the file when it was opened.
  int get size => identity.size;
}
