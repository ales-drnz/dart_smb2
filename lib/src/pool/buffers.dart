// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The native buffers that requests carry to a worker, and the pool that
/// lends them to a pool's own transfers.
library;

import 'dart:ffi';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../smb2_error_type.dart';
import '../smb2_exception.dart';

/// A `malloc` buffer shared by whoever may still touch it: the caller, and
/// each request sent with it until the worker can no longer use it.
///
/// Every holder [release]s its hold once; the last one frees the buffer,
/// or hands it back to its [ChunkPool]. A worker that died without exiting
/// keeps its hold for good, so a buffer it may still write is never
/// reused.
final class NativeChunk {
  /// The buffer's address.
  final int address;

  /// Bytes in the buffer.
  final int capacity;

  final ChunkPool? _pool;
  final void Function(int address) _free;
  int _holds = 1;

  NativeChunk._(this.address, this.capacity, this._pool, this._free);

  /// A buffer of one holder, freed with `free` once released.
  NativeChunk.single(
    this.address,
    this.capacity,
    void Function(int address) free,
  ) : _pool = null,
      _free = free;

  /// The first [length] bytes, as a view: valid only while held.
  Uint8List view(int length) =>
      Pointer<Uint8>.fromAddress(address).asTypedList(length);

  /// Whether some holder has not released it yet.
  bool get isHeld => _holds > 0;

  /// Takes one more hold, for a request that is about to use the buffer.
  void hold() {
    assert(_holds > 0, 'a released buffer is not held again');
    _holds++;
  }

  /// Gives back one hold; the last frees the buffer or returns it.
  void release() {
    assert(_holds > 0, 'released more often than held');
    if (--_holds > 0) return;
    final pool = _pool;
    if (pool == null) {
      _free(address);
    } else {
      pool._take(this);
    }
  }
}

/// What a request that fills a buffer answers: the buffer, whose hold
/// passes to the caller, and the bytes it holds.
final class FilledChunk {
  /// The buffer; the caller releases it.
  final NativeChunk chunk;

  /// Bytes the worker wrote at its start.
  final int length;

  /// [length] bytes in [chunk].
  const FilledChunk(this.chunk, this.length);

  /// The bytes, as a view: valid only while [chunk] is held.
  Uint8List get bytes => chunk.view(length);
}

/// Native buffers kept for a pool's own transfers (downloads, uploads,
/// copies), so a chunk does not cost a fresh `malloc` and its first-touch
/// page faults each time.
///
/// Only buffers whose last holder released them come back, so none is
/// lent while a worker may still write it. [keep] of them wait for the
/// next transfer; the rest, and all of them once [close] is called, are
/// freed.
final class ChunkPool {
  /// The most buffers kept idle.
  final int keep;

  final List<NativeChunk> _idle = [];
  bool _closed = false;

  /// A pool that keeps up to [keep] idle buffers.
  ChunkPool({this.keep = 4});

  /// Buffers allocated by every pool so far, in this isolate. For tests.
  @visibleForTesting
  static int debugAllocated = 0;

  /// Buffers freed by every pool so far, in this isolate. For tests.
  @visibleForTesting
  static int debugFreed = 0;

  /// Buffers lent out again instead of allocated, in this isolate. For
  /// tests.
  @visibleForTesting
  static int debugReused = 0;

  /// Idle buffers, for tests.
  @visibleForTesting
  int get idle => _idle.length;

  /// A buffer of at least [capacity] bytes, held once by the caller.
  NativeChunk acquire(int capacity) {
    for (var i = _idle.length - 1; i >= 0; i--) {
      final c = _idle[i];
      // Not a much larger one: a small transfer would pin it.
      if (c.capacity >= capacity && c.capacity <= capacity * 2) {
        _idle.removeAt(i);
        c._holds = 1;
        debugReused++;
        return c;
      }
    }
    final size = max(capacity, 1);
    final Pointer<Uint8> buf;
    try {
      buf = malloc<Uint8>(size);
      // package:ffi reports a failed allocation as an ArgumentError.
      // ignore: avoid_catching_errors
    } on ArgumentError {
      throw Smb2Exception(
        'Cannot allocate $size bytes for a transfer',
        type: Smb2ErrorType.invalidParam,
      );
    }
    debugAllocated++;
    return NativeChunk._(buf.address, size, this, _freeAddress);
  }

  /// Frees the idle buffers; those still held are freed when released.
  void close() {
    _closed = true;
    for (final c in _idle) {
      _freeAddress(c.address);
    }
    _idle.clear();
  }

  void _take(NativeChunk chunk) {
    if (_closed || _idle.length >= keep) {
      _freeAddress(chunk.address);
    } else {
      _idle.add(chunk);
    }
  }

  static void _freeAddress(int address) {
    malloc.free(Pointer<Uint8>.fromAddress(address));
    debugFreed++;
  }
}
