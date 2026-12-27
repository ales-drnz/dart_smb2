// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Who owns a transfer's native buffer, and when it is lent again: never
/// while a worker may still write it.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

// ignore: implementation_imports, the buffers are package-internal
import 'package:dart_smb2/src/pool/buffers.dart';
import 'package:test/test.dart';

/// Lends a buffer, as `readChunks` does, and takes it again for a worker's
/// read, then sends its address and waits to be killed.
Future<void> _killedWhileWritten(SendPort out) async {
  final pool = ChunkPool();
  final chunk = pool.acquire(_small);
  chunk.view(_small).fillRange(0, _small, 0xAB);
  chunk.lend(_small);
  chunk.release();
  out.send(pool.acquire(_small).address);
  await Completer<void>().future;
}

/// Small enough for the allocator to write its own notes in the first bytes
/// once the buffer is freed.
const int _small = 1000;

void main() {
  late ChunkPool pool;
  late int allocated, freed;

  setUp(() {
    pool = ChunkPool(keep: 2);
    allocated = ChunkPool.debugAllocated;
    freed = ChunkPool.debugFreed;
  });
  // Nothing a test took stays allocated.
  tearDown(() {
    pool.close();
    expect(ChunkPool.debugFreed - freed, ChunkPool.debugAllocated - allocated);
  });

  test('a released buffer is lent again', () {
    final first = pool.acquire(1024);
    first.release();
    final second = pool.acquire(1000);
    expect(second.address, first.address);
    expect(ChunkPool.debugAllocated - allocated, 1);
    second.release();
  });

  test('a lent list outlives the release and the pool', () {
    final chunk = pool.acquire(_small);
    chunk.view(_small).fillRange(0, _small, 0xAB);
    final kept = chunk.lend(_small);
    chunk.release();
    pool.close();
    expect(kept, everyElement(0xAB));
  });

  // The worker is another isolate: it goes on writing there.
  test('a lent buffer in use again outlives its isolate', () async {
    final address = ReceivePort();
    final gone = ReceivePort();
    final isolate = await Isolate.spawn(
      _killedWhileWritten,
      address.sendPort,
      onExit: gone.sendPort,
    );
    final buffer = Pointer<Uint8>.fromAddress(await address.first as int);
    isolate.kill(priority: Isolate.immediate);
    await gone.first;
    expect(buffer.asTypedList(_small), everyElement(0xAB));
  });

  test('a buffer someone still holds is not lent', () {
    final late = pool.acquire(1024)..hold();
    // The caller left; the worker may still write it.
    late.release();
    expect(late.isHeld, isTrue);
    expect(pool.idle, 0);
    final other = pool.acquire(1024);
    expect(other.address, isNot(late.address));
    late.release();
    expect(late.isHeld, isFalse);
    expect(pool.idle, 1);
    other.release();
  });

  test('a much larger buffer does not serve a small transfer', () {
    pool.acquire(4096).release();
    final small = pool.acquire(1024);
    expect(small.capacity, 1024);
    small.release();
  });

  test('it keeps no more idle buffers than its limit', () {
    final chunks = [for (var i = 0; i < 4; i++) pool.acquire(64)];
    for (final chunk in chunks) {
      chunk.release();
    }
    expect(pool.idle, 2);
    expect(ChunkPool.debugFreed - freed, 2);
  });

  test('the idle buffers go once no transfer used one for a while', () {
    pool.acquire(64).release();
    pool.freeUnused();
    expect(pool.idle, 1);
    final held = pool.acquire(4096);
    pool
      ..freeUnused()
      ..freeUnused();
    expect(pool.idle, 0);
    expect(ChunkPool.debugFreed - freed, 1);
    // One still held is not touched, and comes back.
    held.release();
    expect(pool.idle, 1);
  });

  test('a pool that rests keeps none once its transfers are over', () {
    final (a, b) = (pool.acquire(64), pool.acquire(64));
    pool.acquire(64).release();
    pool.resting = true;
    expect(pool.idle, 0);
    // The transfer goes on, and uses its buffers again.
    a.release();
    expect(pool.idle, 1);
    b.release();
    expect(pool.idle, 0);
    expect(ChunkPool.debugFreed - freed, 3);
    pool.resting = false;
    pool.acquire(64).release();
    expect(pool.idle, 1);
  });

  test('a buffer released after the pool closed is freed', () {
    final chunk = pool.acquire(64);
    pool.close();
    expect(ChunkPool.debugFreed - freed, 0);
    chunk.release();
    expect(ChunkPool.debugFreed - freed, 1);
    expect(pool.idle, 0);
  });

  test('a buffer of its own is freed by its last holder, once', () {
    final gone = <int>[];
    final chunk = NativeChunk.single(4096, 16, gone.add)..hold();
    chunk.release();
    expect(gone, isEmpty);
    chunk.release();
    expect(gone, [4096]);
  });

  test('the bytes of a filled buffer are those the worker wrote', () {
    final chunk = pool.acquire(8);
    chunk.view(8).setAll(0, [1, 2, 3, 4, 5, 6, 7, 8]);
    expect(FilledChunk(chunk, 3).bytes, Uint8List.fromList([1, 2, 3]));
    chunk.release();
  });

  test('an empty transfer still gets a buffer', () {
    final chunk = pool.acquire(0);
    expect(chunk.capacity, 1);
    chunk.release();
  });
}
