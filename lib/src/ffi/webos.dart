// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// libsmb2 on webOS, whose flutter-webos runs no build hook.
///
/// There is no code asset for the @Native bindings there, and the VM looks
/// for a symbol without one in the whole process. webos/CMakeLists.txt puts
/// the library in the app, and loading it with RTLD_GLOBAL makes its symbols
/// part of the process. [DynamicLibrary.open] would keep them local.
library;

import 'dart:ffi';
import 'dart:io' show File, Platform;

import 'package:ffi/ffi.dart';

const int _rtldNow = 2;
const int _rtldGlobal = 0x100;

/// Where webos/CMakeLists.txt's library is in the app of [executable], or
/// `null` on another platform or when it is not there ([exists]). The name
/// is its own: the hook's libdart_smb2.so is never taken for it.
String? webosLibsmb2({
  required bool isLinux,
  required String executable,
  required bool Function(String path) exists,
}) {
  if (!isLinux) return null;
  final path = '${File(executable).parent.path}/lib/libdart_smb2_webos.so';
  return exists(path) ? path : null;
}

/// Adds the library at [path] to the process, for every isolate. Throws an
/// [ArgumentError] with the loader's reason when it cannot.
void loadGlobally(String path) {
  final process = DynamicLibrary.process();
  final dlopen = process
      .lookupFunction<
        Pointer<Void> Function(Pointer<Utf8>, Int),
        Pointer<Void> Function(Pointer<Utf8>, int)
      >('dlopen');
  final dlerror = process
      .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
        'dlerror',
      );
  using((arena) {
    final name = path.toNativeUtf8(allocator: arena);
    if (dlopen(name, _rtldNow | _rtldGlobal) != nullptr) return;
    final why = dlerror();
    throw ArgumentError(
      'cannot load $path: ${why == nullptr ? 'no reason' : why.toDartString()}',
    );
  });
}

/// Loads the libsmb2 of a webOS app. Nothing on the other platforms, where
/// the build hook bundles it.
void loadWebosLibsmb2() {
  final path = webosLibsmb2(
    isLinux: Platform.isLinux,
    executable: Platform.resolvedExecutable,
    exists: (path) => File(path).existsSync(),
  );
  if (path != null) loadGlobally(path);
}
