// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Which paths each change holds while it is under way, and when two paths
/// are the same one: what makes a change wait for another in its way.
library;

// ignore: implementation_imports, the requests are package-internal
import 'package:dart_smb2/src/pool/protocol.dart';
import 'package:test/test.dart';

void main() {
  // Not constants, for the constructors to run.
  final file = ['dir', 'a.txt'].join('/');
  final other = ['dir', 'b.txt'].join('/');

  test('a change of one file holds that file alone', () {
    final changes = <Mutation>[
      WriteFile(file, 1),
      CreateFile(file, 1),
      WriteRange(file, 1, 0),
      DeleteFile(file),
      Truncate(file, 0),
      SetFileTimes(file, modifiedUs: 1),
      OpenWrite(file, truncate: true, temporary: false),
    ];
    for (final change in changes) {
      expect(change.conflicts, [file], reason: '${change.runtimeType}');
      expect(change.coversTree, isFalse, reason: '${change.runtimeType}');
    }
  });

  test('a link and a copy hold what they make, not what they read', () {
    for (final Mutation change in [Link(file, other), OpenCopy(file, other)]) {
      expect(change.conflicts, [other], reason: '${change.runtimeType}');
      expect(change.coversTree, isFalse, reason: '${change.runtimeType}');
    }
  });

  test('a rename holds both its paths, and what is below them', () {
    final rename = Rename(file, other, overwrite: false);
    expect(rename.conflicts, [file, other]);
    expect(rename.coversTree, isTrue);
  });

  test('the rename that ends a transfer is not for the interactive worker', () {
    expect(Rename(file, other, overwrite: true).isInteractive, isTrue);
    expect(
      Rename(file, other, overwrite: true, endsTransfer: true).isInteractive,
      isFalse,
    );
  });

  test('short calls are for the interactive worker, transfers are not', () {
    final short = <Request<Object?>>[
      ListDirectory(file),
      Stat(file),
      StatVfs(file),
      Readlink(file),
      Mkdir(file),
      Rmdir(file),
      DeleteFile(file),
      Link(file, other),
      Symlink(other, file, directory: false),
    ];
    for (final request in short) {
      expect(request.isInteractive, isTrue, reason: '${request.runtimeType}');
    }
    final transfers = <Request<Object?>>[
      ReadFile(file),
      OpenRead(file, 0, short.length),
      ReadHandle(short.length, 0, 1),
      ReadHandleInto(short.length, 0, 1),
      WriteFile(file, 1),
      WriteHandle(short.length, 1, 0),
      CopyChunks(short.length, 2, 0, 1),
    ];
    for (final request in transfers) {
      expect(request.isInteractive, isFalse, reason: '${request.runtimeType}');
    }
  });

  test('the removal of a directory holds what is below it', () {
    expect(Rmdir(file).conflicts, [file]);
    expect(Rmdir(file).coversTree, isTrue);
  });

  test('a batch holds what it changes', () {
    final paths = [file, other];
    for (final kind in [BatchKind.delete, BatchKind.mkdir, BatchKind.rmdir]) {
      final batch = Batch(kind, paths);
      expect(batch.conflicts, paths, reason: '$kind');
      // A file open below a directory keeps it from going.
      expect(batch.coversTree, kind == BatchKind.rmdir, reason: '$kind');
    }
  });

  test('a batch of copies holds its targets, not its sources', () {
    final batch = Batch.copy([file], ['$other.part'], [other], overwrite: true);
    expect(batch.conflicts, [other]);
    expect(batch.coversTree, isFalse);
  });

  test('two spellings of a path are the same one', () {
    for (final same in [
      'Dir/A.txt',
      '/dir/a.txt',
      '//dir//a.txt',
      r'\dir\a.txt',
      'dir/a.txt/',
    ]) {
      expect(pathKey(same), 'dir/a.txt', reason: same);
    }
    expect(pathKey('/'), '');
    expect(pathKey('dir/a.txt'), isNot(pathKey('dir/a.txt2')));
  });

  test('a cancel tells a pipelined worker of reads, not of removals', () {
    for (final Request<Object?> r in [
      ReadFile(file),
      ReadRange(file, 0, 1),
      Stat(file),
      ListDirectory(file),
      Open(file),
      WriteFile(file, 1),
    ]) {
      expect(abortable(r), isTrue, reason: '${r.runtimeType}');
    }
    for (final Request<Object?> r in [
      DeleteFile(file),
      Rename(file, other, overwrite: false),
      CreateFile(file, 1),
      Batch(BatchKind.delete, [file]),
    ]) {
      expect(abortable(r), isFalse, reason: '${r.runtimeType}');
    }
  });
}
