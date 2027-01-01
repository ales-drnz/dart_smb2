// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../ffi/allocate.dart';
import '../ffi/wake.dart';
import '../smb2_cancel_token.dart';
import '../smb2_client.dart';
import '../smb2_error_type.dart';
import '../smb2_exception.dart';
import '../smb2_types.dart';
import 'buffers.dart';
import 'file_identity.dart';
import 'handle.dart';
import 'protocol.dart';
import 'watch.dart';
import 'window.dart';
import 'worker.dart';

export 'handle.dart' show Smb2File, Smb2PoolHandle;

part 'calls.dart';
part 'dispatcher.dart';
part 'logins.dart';
part 'paths.dart';
part 'server_copy.dart';
part 'transfers.dart';
part 'trees.dart';
part 'uploads.dart';
part 'watch_stream.dart';

/// SMB2/3 client for async code: a pool of worker isolates, each with its
/// own connection to the share.
///
/// Every method is async and safe to call from the UI isolate. Calls go to
/// the least busy worker; a file handle stays on the worker that opened it,
/// unless that worker cannot reconnect while another can read.
/// When a worker's connection drops, the pool reconnects it and repeats the
/// call once, for every call that is safe to repeat (see [connect]).
///
/// ```dart
/// final pool = await Smb2Pool.connect(
///   host: '192.168.1.10',
///   share: 'Music',
///   user: 'user',
///   password: 'pass',
/// );
/// try {
///   final entries = await pool.listDirectory('');
///   final cover = await pool.readFile('Artist/cover.jpg');
/// } finally {
///   await pool.disconnect();
/// }
/// ```
///
/// {@category Connection}
/// {@category Platforms}
final class Smb2Pool extends _PoolCore
    with
        _PoolLogins,
        _PoolCalls,
        _PoolServerCopy,
        _PoolTransfers,
        _PoolUploads,
        _PoolTrees,
        _PoolWatch {
  Smb2Pool._(super._slots, super._params, super._board);

  /// Connects [workers] worker isolates to [share] on [host].
  ///
  /// [host] is a name or an address, with the port when it is not 445:
  /// `nas:1445`, `[fd00::10]:1445`.
  ///
  /// Completes once the first worker has connected; the others join behind
  /// it, in parallel, so bad credentials cost one failed login. When the
  /// server refuses some of them (a limit on the connections), the pool
  /// works with those it has. It tries the others again after 1, 2, 4 and
  /// up to 32 seconds, or one every five minutes when it is the login that
  /// is refused.
  ///
  /// [timeout] bounds every request a worker makes, the connection
  /// included; a request that runs out of it fails with
  /// [Smb2ErrorType.timeout] and the worker reconnects. A reply that is
  /// still arriving, on a slow link, is waited for beyond it. Most calls are
  /// then sent once more, so they may take twice as long to fail.
  /// [connectTimeout],
  /// when given, bounds the connections instead, the reconnects included,
  /// as in [Smb2Client.connect].
  ///
  /// With [idleCheck], a worker that has had nothing to do for that long,
  /// the device's sleep included, sends an echo that gives up after 5
  /// seconds (or [timeout], when shorter): on a timer, and before its next
  /// call. One that fails reconnects the worker, so a call after a long
  /// pause (an app back from the background, a NAS that restarted) waits
  /// for the echo rather than for its own [timeout] on a dead line. A
  /// minute by default; with [Duration.zero] it is off, and an idle pool
  /// sends no request, only the system's TCP keepalive. [pauseChecks]
  /// stops the timer while the app is in the background. Whatever it is,
  /// when one line drops the other idle workers are checked at once, and a
  /// call on one of them waits for its check.
  ///
  /// After a network failure the pool reconnects the worker and repeats
  /// the call once, when repeating cannot change the outcome: reads,
  /// listings, metadata, writes at an offset, whole-file writes, truncates
  /// and timestamps. [mkdir], [rmdir], [deleteFile] and [rename] are not
  /// repeated blindly, as the server may have done them before the
  /// connection dropped: the pool looks at the share once reconnected, and
  /// the call succeeds when the change is there, is sent again once when
  /// it is not, and fails when that cannot be told. [link] and [symlink]
  /// are not repeated, and their failure reaches the caller.
  ///
  /// A read on an open file, with the streams and downloads made of them,
  /// goes on longer: for up to [resumeWithin] after the connection was lost
  /// it waits for the network, or for the share, to return, and it goes to
  /// another worker when its own cannot reconnect. With [Duration.zero] it
  /// is repeated once, as any call. The file opened again must be the one it
  /// was, by its id on the server, or its times and size where there is
  /// none; the call fails with [Smb2ErrorType.io] when another has taken its
  /// place, for a handle that writes too.
  ///
  /// When a reconnect fails, the slot's calls go to the other workers, and
  /// the slot tries again in the background, from 1 to 32 seconds apart,
  /// after a network failure. A refusal (the credentials) is kept for five
  /// minutes: reconnects fail with it at once, and one login is tried per
  /// interval for the whole pool. A share that is missing, as on a server
  /// that is still starting, is tried again after 1 to 32 seconds.
  ///
  /// The credentials work as in [Smb2Client.connect]: without a [user], or
  /// with a null [password], the logon is anonymous; `password: ''` logs on
  /// to an account whose password is empty.
  ///
  /// Throws the first worker's [Smb2Exception] when it cannot connect:
  /// [Smb2ErrorType.auth] for bad credentials,
  /// [Smb2ErrorType.notFound] for a share that does not exist, a network
  /// failure for a host that does not answer. [workers] below 1, and an
  /// [idleCheck] above zero but under a second, throw
  /// [Smb2ErrorType.invalidParam].
  ///
  /// Without [workers] the pool has four, and a fifth kept for the short
  /// calls ([interactiveWorkers]); a [pipelined] one has just the four.
  /// With [workers], or [interactiveWorkers], it has what they say: 4 and
  /// 0 for the one left out.
  ///
  /// [interactiveWorkers] of the [workers] serve only the calls that take
  /// a round trip or a few: [stat], [exists], [listDirectory], [statvfs],
  /// [readlink], [echo], [mkdir], [rmdir], [deleteFile], [rename], [link],
  /// [symlink], [truncate] and [setFileTimes]. The others serve the opens,
  /// the reads and writes and the tree walks, and the short calls too while
  /// they are in none of those. A worker serves its calls one at a time, so
  /// with a transfer on every worker a [stat] waits for the chunk sent
  /// before it; with an interactive one, it waits only for the calls of its
  /// kind. When every worker of one kind is down, its calls go to the other
  /// kind until it is back. It must be less than [workers]; with 0 every
  /// worker serves every call.
  ///
  /// With [pipelined] each worker keeps several requests in
  /// flight on its connection, so that none waits for a whole chunk of a
  /// transfer or for each other:
  ///
  /// - the reads and writes through a handle, with the streams, downloads
  ///   and uploads made of them, in requests of 16 to 512 KiB. The workers
  ///   share the bytes on the way, only as many as keep the link busy: while
  ///   they move, an echo measures how long a short call waits behind them,
  ///   and the pool aims at 4 ms over the round trip, or half of it when
  ///   that is more. Another program on the same link gets the larger part
  ///   of it;
  /// - [stat], [exists], [fileSize], [statvfs], [echo], [listDirectory], the
  ///   opens for reading, the closes, and [readFile] and [readFileRange] of
  ///   what one request carries, the small uploads and the batches of
  ///   [copyTree] and [rmdir]: 32 at most, and the next ones wait their turn.
  ///   The rest of a larger file or range is read as through a handle, one
  ///   at a time on each worker.
  ///
  /// A call goes to the least busy worker, and among those with nothing to
  /// do usually to the one used last: after a rest a connection starts
  /// slowly. The writes go around instead, and so do the files opened after
  /// a rest and the calls behind a long read or a large listing.
  ///
  /// The changes to paths ([mkdir], [rename], [deleteFile], [writeFile],
  /// ...), the opens for writing and the other calls are served in turn, and
  /// serve the ones in flight while they wait. A stream or an upload keeps
  /// its next chunk queued, and a tree walk ([streamDirectory]) lists four
  /// directories ahead, even on a pool of one worker.
  ///
  /// Calls on one handle keep their order: a close, a flush or a truncation
  /// waits for the reads and writes sent before it, and a write for those of
  /// the same range. Other calls you do not await may end in another order
  /// than you made them, as across workers: a [stat] of a file still being
  /// written through a handle may give the size of before.
  ///
  /// [cancelToken] ends the connect at once with a
  /// [Smb2ErrorType.cancelled] error: the workers' isolates are dropped,
  /// and what libsmb2 is in the middle of ends within [connectTimeout],
  /// or [timeout] without it.
  static Future<Smb2Pool> connect({
    required String host,
    required String share,
    String? user,
    String? password,
    String? domain,
    int? workers,
    int? interactiveWorkers,
    Duration timeout = const Duration(seconds: 30),
    Duration? connectTimeout,
    Duration idleCheck = const Duration(minutes: 1),
    bool seal = false,
    bool signing = false,
    Smb2Version version = Smb2Version.any,
    bool pipelined = false,
    Duration resumeWithin = const Duration(seconds: 30),
    Smb2CancelToken? cancelToken,
  }) async {
    if (workers == null && interactiveWorkers == null && !pipelined) {
      workers = 5;
      interactiveWorkers = 1;
    }
    workers ??= 4;
    interactiveWorkers ??= 0;
    if (workers < 1) {
      throw const Smb2Exception(
        'A pool needs at least one worker',
        type: Smb2ErrorType.invalidParam,
      );
    }
    if (interactiveWorkers < 0 || interactiveWorkers >= workers) {
      throw const Smb2Exception(
        'interactiveWorkers must be at least 0 and less than workers',
        type: Smb2ErrorType.invalidParam,
      );
    }
    if (idleCheck > Duration.zero && idleCheck < const Duration(seconds: 1)) {
      throw const Smb2Exception(
        'idleCheck must be zero (off) or at least one second',
        type: Smb2ErrorType.invalidParam,
      );
    }
    final params = ConnectParams(
      host: host,
      share: share,
      user: user,
      password: password,
      domain: domain,
      timeout: timeout,
      connectTimeout: connectTimeout,
      idleCheck: idleCheck,
      resumeWithin: resumeWithin,
      seal: seal,
      signing: signing,
      version: version,
      pipelined: pipelined,
    );
    cancelToken?.throwIfCancelled();
    final board = pipelined ? LinkBoard.allocate(workers) : 0;
    final pool = Smb2Pool._(
      List.generate(workers, (i) => Slot(interactive: i < interactiveWorkers!)),
      params,
      board,
    );
    try {
      // One that serves every call, while it is alone.
      await pool._connectFirst(pool._slots[interactiveWorkers], cancelToken);
    } catch (_) {
      if (board != 0) LinkBoard.giveBack(board);
      rethrow;
    }
    pool
      .._joinOthers()
      .._startIdleChecks();
    return pool;
  }

  /// Lists the shares of [host] from a short-lived isolate, without a pool.
  /// [seal], [signing] and [version] work as in [connect].
  ///
  /// [cancelToken] ends the call at once with a [Smb2ErrorType.cancelled]
  /// error. The isolate is left to finish, within [timeout], and to free
  /// its connection; its answer is dropped.
  static Future<List<Smb2ShareInfo>> listSharesOn({
    required String host,
    String? user,
    String? password,
    String? domain,
    Duration timeout = const Duration(seconds: 15),
    bool seal = false,
    bool signing = false,
    Smb2Version version = Smb2Version.any,
    Smb2CancelToken? cancelToken,
  }) async {
    cancelToken?.throwIfCancelled();
    final done = Completer<List<Smb2ShareInfo>>();
    // A cancel completes it before a failed spawn could be awaited.
    done.future.ignore();
    final port = RawReceivePort((Object? m) {
      if (done.isCompleted) return;
      switch (m) {
        case List<Smb2ShareInfo>():
          done.complete(m);
        case Smb2Exception():
          done.completeError(m);
        case List<Object?>(:final first):
          // onError: [error, stack].
          done.completeError(
            Smb2Exception(
              'The share listing isolate failed: $first',
              type: Smb2ErrorType.connection,
              cause: first,
            ),
          );
        default:
          // onExit before a reply.
          done.completeError(
            const Smb2Exception(
              'The share listing isolate exited',
              type: Smb2ErrorType.connection,
            ),
          );
      }
    }, 'dart_smb2 listShares');
    final unlink =
        cancelToken?.register(() {
          if (!done.isCompleted) {
            done.completeError(cancelToken.cancelledException());
          }
        }) ??
        () {};
    try {
      await Isolate.spawn(
        _listShares,
        (
          port.sendPort,
          host,
          user,
          password,
          domain,
          timeout,
          seal,
          signing,
          version,
        ),
        onExit: port.sendPort,
        onError: port.sendPort,
        debugName: 'dart_smb2 listShares',
      );
      return await done.future;
    } finally {
      unlink();
      // The isolate is not killed: a kill skips the finally that destroys
      // its libsmb2 context, whose socket and session would stay open. A
      // cancelled one finishes on its own and its answer finds no port.
      port.close();
    }
  }

  /// Opens [path], runs [body] with the open [Smb2File], and closes it on
  /// every exit path.
  ///
  /// The open brings the size of the file and its first [head] bytes, all
  /// in one round trip, and [Smb2File.read] answers from those bytes. A file
  /// that another client changes meanwhile keeps showing its old start: with
  /// a [head] of 0 every read asks the server. The call returns without
  /// waiting for the server to close the file. Until it has, another client
  /// can delete or rename the file, but not write over it if it needs the
  /// file for itself.
  ///
  /// With [knownSize], [Smb2File.size] is that one instead; it saves no
  /// request.
  ///
  /// ```dart
  /// final header = await pool.withFile('Music/song.flac', (file) {
  ///   return file.read(length: min(file.size, 64 * 1024));
  /// });
  /// ```
  Future<T> withFile<T>(
    String path,
    FutureOr<T> Function(Smb2File file) body, {
    int? knownSize,
    int head = 16 * 1024,
    Smb2CancelToken? cancelToken,
  }) async {
    final Smb2PoolHandle handle;
    final int size;
    Uint8List? first;
    (Smb2PoolHandle, Uint8List, int)? opened;
    if (head > 0) {
      try {
        // Shared for deletion too: the close is not waited for below, and
        // until the server has it another client could not delete the file.
        opened = await _openRead(
          path,
          0,
          head,
          shareDelete: true,
          cancelToken: cancelToken,
        );
      } on Smb2Exception catch (e) {
        // Another program has the start of the file locked: it opens all
        // the same, and the body may want another part of it.
        if (e.ntStatus != 0xC0000054) rethrow; // FILE_LOCK_CONFLICT
      }
    }
    if (opened != null) {
      handle = opened.$1;
      first = opened.$2;
      size = knownSize ?? opened.$3;
    } else if (knownSize != null) {
      handle = await openFile(path, cancelToken: cancelToken);
      size = knownSize;
    } else {
      (handle, size) = await openFileWithSize(path, cancelToken: cancelToken);
    }
    // At the cancel itself, which fails the reads that follow it: a change of
    // the file waits for the close.
    final unlink = cancelToken?.register(() => _closeLater(handle)) ?? _noop;
    final T result;
    try {
      result = await body(Smb2File(this, handle, size, cancelToken, first));
    } catch (_) {
      _closeLater(handle);
      rethrow;
    } finally {
      unlink();
    }
    if (first != null) {
      _closeLater(handle);
    } else {
      await closeHandle(handle);
    }
    return result;
  }

  /// Closes every worker: each closes its handles and logs off.
  ///
  /// Requests a worker has already been sent finish first (a worker that
  /// does not finish within 5 seconds is killed, and they fail with a
  /// [Smb2ErrorType.connection] error). Calls waiting for a reconnect, and
  /// calls made later, fail with a [Smb2ErrorType.state] error. A reconnect
  /// in progress is aborted. The watches end as [watch] describes.
  ///
  /// Every call returns the same future: a second one, made while the
  /// first is still closing, completes with it.
  Future<void> disconnect() => _disconnecting ??= _disconnect();

  Future<void> _disconnect() async {
    _ending = true;
    _stopChecks();
    if (_slots.any((slot) => slot.held > 0)) {
      // The calls made before wait for an echo, 5 seconds at most: they are
      // sent as they would be without the check, unless the line is dead.
      await Future.wait([for (final slot in _slots) ?slot.echo]);
      await Future<void>.delayed(Duration.zero);
    }
    if (_undoing.isNotEmpty) {
      await Future.wait(
        _undoing.toList(),
      ).timeout(_undoLimit, onTimeout: () => const []);
    }
    _closed = true;
    _closing.cancel();
    _refusalRetry?.cancel();
    _refusalRetry = null;
    _leftOutRetry?.cancel();
    _leftOutRetry = null;
    await Future.wait([for (final watch in _watches.toList()) watch.stop()]);
    // Wait for the reconnects so nothing outlives this call.
    await Future.wait(_reconnects.toList());
    await Future.wait(_slots.map((s) => s.worker.close()));
    _chunks.close();
    if (_board != 0) LinkBoard.giveBack(_board);
  }

  /// How long a slot whose reconnect the server refused waits before it
  /// tries again. Shortened by tests.
  @visibleForTesting
  static Duration debugRefusedRetry = const Duration(minutes: 5);

  /// Whether a pool with [connect]'s `idleCheck` checks its idle workers
  /// on a timer too, besides before a call. For tests.
  @visibleForTesting
  static bool debugIdleTimer = true;

  /// The [Probe]s sent so far, in this isolate. For tests.
  @visibleForTesting
  static int debugProbes = 0;

  /// Server-side copy requests answered so far, in this isolate. For
  /// tests.
  @visibleForTesting
  static int debugServerCopies = 0;

  /// The default chunk of [streamFile] and [downloadToFile]: 4 MiB.
  static const int defaultChunkSize = 4 * 1024 * 1024;
}

void _noop() {}

/// Entry point of the isolate of [Smb2Pool.listSharesOn]: sends the shares,
/// or the [Smb2Exception] the listing failed with.
void _listShares(
  (
    SendPort,
    String,
    String?,
    String?,
    String?,
    Duration,
    bool,
    bool,
    Smb2Version,
  )
  args,
) {
  final (reply, host, user, password, domain, timeout, seal, signing, version) =
      args;
  try {
    listSharesInto(
      // Sent before the logoff, which the caller has no use for.
      reply.send,
      host: host,
      user: user,
      password: password,
      domain: domain,
      timeout: timeout,
      seal: seal,
      signing: signing,
      version: version,
    );
  } on Smb2Exception catch (e) {
    reply.send(e);
  }
}
