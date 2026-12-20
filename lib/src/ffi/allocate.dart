// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The native buffers of the transfers, and how their allocation fails.
library;

import 'dart:ffi';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import '../smb2_error_type.dart';
import '../smb2_exception.dart';

/// [n] bytes from `malloc`, for [what] (as in "Cannot allocate 8 bytes for
/// [what]"), of the file at [path] when there is one; the caller frees
/// them.
///
/// package:ffi reports a failed allocation as an [ArgumentError], an
/// [Error] the caller would not catch; it fails here as an
/// [Smb2ErrorType.invalidParam], as a length too large to ask for does.
///
/// A size the platform's `size_t` does not hold, such as 4 GiB on a 32-bit
/// device, fails the same way: `malloc` would get it cut to its low bits.
@internal
Pointer<Uint8> allocateBytes(int n, String what, [String? path]) {
  try {
    if (!fitsNative(n, sizeOf<IntPtr>())) throw ArgumentError.value(n);
    return malloc<Uint8>(n);
    // ignore: avoid_catching_errors
  } on ArgumentError {
    throw Smb2Exception(
      'Cannot allocate $n bytes for $what',
      type: Smb2ErrorType.invalidParam,
      path: path,
    );
  }
}

/// Whether [n] bytes can be asked of `malloc` on a platform whose pointers
/// are [wordBytes] long: on 32 bits, up to 2 GiB, which a Dart typed list
/// over it can also cover.
@visibleForTesting
bool fitsNative(int n, int wordBytes) =>
    n >= 0 && (wordBytes >= 8 || n <= 0x7FFFFFFF);
