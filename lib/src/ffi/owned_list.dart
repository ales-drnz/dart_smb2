// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Lists over native memory that is freed with them.
///
/// The finalizer of `asTypedList`, like every [NativeFinalizer], also runs
/// when the isolate that attached it ends. `Isolate.run` hands a list to
/// another isolate without copying it and then ends its own: the list would
/// be over freed memory. A finalizable handle of the VM's API (dart_api.h)
/// belongs to the isolate group, so to every isolate of the program: the
/// memory goes with the last list on it, wherever that is.
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import 'libsmb2.g.dart';

/// The first [length] bytes of [buffer], which `malloc` gave, as a list that
/// frees it once collected.
@internal
Uint8List ownedList(Pointer<Uint8> buffer, int length) {
  final list = buffer.asTypedList(length);
  ListOwner(list, buffer, length);
  return list;
}

/// Frees a buffer once [list] is collected, until [detach].
@internal
final class ListOwner {
  /// The list over the buffer.
  final Uint8List list;
  final Pointer<smb2_release> _release;
  late final Pointer<Void> _handle;

  /// Gives [buffer], of [size] bytes from `malloc`, to [list].
  ListOwner(this.list, Pointer<Uint8> buffer, int size)
    : _release = malloc<smb2_release>() {
    _release.ref
      ..free = malloc.nativeFree
      ..buffer = buffer.cast();
    _handle = _newHandle(list, _release.cast(), size, _callback);
  }

  /// Leaves the buffer to the caller again. Once, and while [list] is still
  /// reachable: this object keeps it so.
  void detach() {
    _deleteHandle(_handle, list);
    malloc.free(_release);
  }
}

final Pointer<Void> _callback =
    Native.addressOf<
          NativeFunction<Void Function(Pointer<Void>, Pointer<Void>)>
        >(smb2_release_buffer)
        .cast();

typedef _NewHandle =
    Pointer<Void> Function(Object, Pointer<Void>, int, Pointer<Void>);
final _NewHandle _newHandle = _vmFunction('Dart_NewFinalizableHandle')
    .cast<
      NativeFunction<
        Pointer<Void> Function(Handle, Pointer<Void>, IntPtr, Pointer<Void>)
      >
    >()
    .asFunction();

typedef _DeleteHandle = void Function(Pointer<Void>, Object);
final _DeleteHandle _deleteHandle = _vmFunction(
  'Dart_DeleteFinalizableHandle',
).cast<NativeFunction<Void Function(Pointer<Void>, Handle)>>().asFunction();

/// The DartApi and DartApiEntry of dart_api_dl_impl.h, the table with which
/// native code reaches the VM. Its layout and the names in it stay as they
/// are within a major version, 2 since Dart 2.15.
final class _Api extends Struct {
  @Int()
  external int major;

  @Int()
  external int minor;

  external Pointer<_ApiEntry> functions;
}

final class _ApiEntry extends Struct {
  external Pointer<Utf8> name;
  external Pointer<Void> function;
}

Pointer<Void> _vmFunction(String name) {
  final api = NativeApi.initializeApiDLData.cast<_Api>().ref;
  if (api.major == 2) {
    for (var e = api.functions; e.ref.name != nullptr; e += 1) {
      if (e.ref.name.toDartString() == name) return e.ref.function;
    }
  }
  throw UnsupportedError('dart_smb2: this Dart VM has no $name');
}
