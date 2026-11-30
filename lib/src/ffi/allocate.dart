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
@internal
Pointer<Uint8> allocateBytes(int n, String what, [String? path]) {
  try {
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
