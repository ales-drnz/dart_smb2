// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Package-internal access to a pool's workers for the concurrency tests.
/// Not exported by `package:dart_smb2/dart_smb2.dart`.
library;

import 'package:meta/meta.dart';

import 'buffers.dart';
import 'handle.dart';
import 'pool.dart';
import 'protocol.dart';
import 'worker.dart';

export 'buffers.dart' show ChunkPool, NativeChunk;
export 'protocol.dart'
    show
        CloseHandle,
        Echo,
        ReadHandle,
        Stat,
        WriteFile,
        debugProbeSeconds,
        pipelineMaxOps;
export 'watch.dart' show debugWatchEcho;
export 'worker.dart' show Worker, debugClockAhead, singleChunk;

/// The workers behind [pool], in slot order.
@internal
List<Worker> poolWorkers(Smb2Pool pool) => pool.workersForTest;

/// The buffers [pool] lends its own transfers.
@internal
ChunkPool poolChunks(Smb2Pool pool) => pool.chunksForTest;

/// The handles not closed yet on each slot of [pool].
@internal
List<int> poolFiles(Smb2Pool pool) => pool.filesForTest;

/// Whether [pool] has given up on server-side copies.
@internal
bool serverCopyRefused(Smb2Pool pool) => pool.serverCopyRefusedForTest;

/// Completes once every worker of [pool] has joined it, or could not.
@internal
Future<void> poolJoined(Smb2Pool pool) => pool.joinedForTest;

/// The worker-local id of the file [handle] holds open, as the worker
/// knows it.
@internal
int handleIdOf(Smb2PoolHandle handle) => handle.id;

/// Moves [handle] to the slot of [other], as when its own is lost.
@internal
void moveHandle(Smb2PoolHandle handle, Smb2PoolHandle other) =>
    handle.moveTo(other.slot);

/// Test-only faults a worker can be told to simulate.
@internal
extension WorkerFaults on Worker {
  /// The next [count] requests fail with a connection error.
  Future<void> failNext(int count) => call(InjectFailures(count));

  /// The next request never gets a reply.
  Future<void> hangNext() => call(const InjectHang());

  /// The next handle read returns no bytes.
  Future<void> emptyReadNext() => call(const InjectEmptyRead());

  /// The next handle read returns one byte fewer than asked.
  Future<void> shortReadNext() => call(const InjectShortRead());

  /// Every server-side copy from now on is refused, as by a server
  /// without one.
  Future<void> refuseCopy() => call(const InjectRefuseCopy());

  /// How many whole-file calls the worker has made in one request.
  Future<int> fileCompounds() => call(const InjectFileCompounds());

  /// The next rename, delete, mkdir, rmdir, small upload or batch is done
  /// and its reply lost to a connection failure.
  Future<void> loseReplyNext() => call(const InjectLoseReply());

  /// Keeps the worker busy for [milliseconds], without waiting for it.
  void busy(int milliseconds) => post(InjectBusy(milliseconds));

  /// How many calls the worker skipped, cancelled before they started.
  Future<int> skipped() => call(const InjectSkipped());

  /// How many files the worker holds open.
  Future<int> handleCount() => call(const InjectHandleCount());

  /// The next [count] sub-reads of a pipelined worker come back short.
  Future<void> shortSubReadsNext(int count) => call(InjectShortSubReads(count));

  /// The async requests a pipelined worker has in flight on its
  /// connection, this one excluded (it is sync).
  Future<int> inFlight() => call(const InjectInFlight());

  /// The read window of a pipelined worker as it stands, and the size of
  /// its sub-reads; null for a worker that is not pipelined.
  Future<({int window, int subRead})?> readWindow() =>
      call(const InjectWindow());

  /// The worker's isolate exits, as a crash would: the pool is not told.
  void crash() => post(const InjectExit());
}
