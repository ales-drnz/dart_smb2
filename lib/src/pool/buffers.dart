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

import '../ffi/allocate.dart';
import '../ffi/owned_list.dart';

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

  /// The whole buffer as a list that frees it once collected, made the
  /// first time the bytes go to a caller of the package ([lend]).
  Uint8List? _lent;

  /// Frees a lent buffer with the last list on it: there only while no
  /// worker may touch the buffer, as a worker outlives this isolate.
  ListOwner? _owner;

  /// From here on the last list on the buffer frees it, unless a worker may
  /// still use it.
  void _guard() {
    if (_owner != null || _holds > 1) return;
    _owner = ListOwner(_lent!, Pointer.fromAddress(address), capacity);
  }

  /// Nothing frees the buffer while a worker may use it: an isolate that
  /// ends meanwhile leaves it allocated.
  void _unguard() {
    _owner?.detach();
    _owner = null;
  }

  NativeChunk._(this.address, this.capacity, this._pool, this._free);

  /// A buffer of one holder, freed with `free` once released.
  NativeChunk.single(
    this.address,
    this.capacity,
    void Function(int address) free,
  ) : _pool = null,
      _free = free {
    debugSingles++;
  }

  /// The buffers of [NativeChunk.single] neither freed nor given to a
  /// caller yet, in this isolate. For tests.
  @visibleForTesting
  static int debugSingles = 0;

  /// The first [length] bytes, as a view: valid only while held.
  Uint8List view(int length) =>
      Pointer<Uint8>.fromAddress(address).asTypedList(length);

  /// The first [length] bytes as a list that frees the buffer once it is
  /// collected: the last holder's way to give the buffer to the caller.
  Uint8List handOver(int length) {
    assert(_holds == 1 && _pool == null, 'only a buffer of one holder');
    _holds = 0;
    debugSingles--;
    return ownedList(Pointer.fromAddress(address), length);
  }

  /// The first [length] bytes for a caller of the package, who may keep the
  /// list longer than it is told to. It then finds the bytes of a later
  /// read there, never memory that was freed: from here on the buffer is
  /// freed with the last list on it.
  Uint8List lend(int length) {
    assert(_holds > 0, 'only a held buffer');
    final all = _lent ??= Pointer<Uint8>.fromAddress(
      address,
    ).asTypedList(capacity);
    _guard();
    return Uint8List.sublistView(all, 0, length);
  }

  /// Whether some holder has not released it yet.
  bool get isHeld => _holds > 0;

  /// Takes one more hold, for a request that is about to use the buffer.
  void hold() {
    assert(_holds > 0, 'a released buffer is not held again');
    _holds++;
    _unguard();
  }

  /// Gives back one hold; the last frees the buffer or returns it.
  void release() {
    assert(_holds > 0, 'released more often than held');
    if (--_holds > 0) return;
    if (_lent != null) _guard();
    final pool = _pool;
    if (pool == null) {
      debugSingles--;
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

  /// Whether a buffer was lent or came back since the last [freeUnused].
  bool _used = false;

  /// Buffers lent and not back yet.
  int _out = 0;

  /// Whether the pool rests: the idle buffers go now, and those of the
  /// transfers under way with the last that comes back.
  bool get resting => _resting;
  bool _resting = false;
  set resting(bool value) {
    _resting = value;
    if (value) freeIdle();
  }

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
    _used = true;
    _out++;
    for (var i = _idle.length - 1; i >= 0; i--) {
      final c = _idle[i];
      // Not a much larger one: a small transfer would pin it.
      if (c.capacity >= capacity && c.capacity <= capacity * 2) {
        _idle.removeAt(i);
        c._holds = 1;
        c._unguard();
        debugReused++;
        return c;
      }
    }
    final size = max(capacity, 1);
    final Pointer<Uint8> buf;
    try {
      buf = allocateBytes(size, 'a transfer');
    } on Object {
      _out--;
      rethrow;
    }
    debugAllocated++;
    return NativeChunk._(buf.address, size, this, _freeAddress);
  }

  /// Frees the idle buffers; those still held are freed when released.
  void close() {
    _closed = true;
    freeIdle();
  }

  /// Frees the idle buffers; the next transfer makes its own.
  void freeIdle() {
    _idle.forEach(_drop);
    _idle.clear();
  }

  /// [freeIdle], unless a transfer used a buffer since the last call.
  void freeUnused() {
    if (!_used) freeIdle();
    _used = false;
  }

  void _take(NativeChunk chunk) {
    _used = true;
    _out--;
    if (_resting && _out == 0) freeIdle();
    if (_closed || _idle.length >= keep || (_resting && _out == 0)) {
      _drop(chunk);
    } else {
      _idle.add(chunk);
    }
  }

  static void _drop(NativeChunk chunk) {
    if (chunk._lent == null) {
      _freeAddress(chunk.address);
    } else {
      chunk
        .._lent = null
        .._owner = null;
      debugFreed++;
    }
  }

  static void _freeAddress(int address) {
    malloc.free(Pointer<Uint8>.fromAddress(address));
    debugFreed++;
  }
}
