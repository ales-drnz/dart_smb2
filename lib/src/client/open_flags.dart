// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The POSIX open flags of each platform's libc.
part of '../smb2_client.dart';

/// POSIX open flags as smb2_open() reads them: libsmb2 tests O_CREAT and
/// O_TRUNC against the `<fcntl.h>` of the platform the binary was built for,
/// so those two follow the C library's family (see [LibcFamily]). O_RDONLY /
/// O_WRONLY / O_RDWR are 0 / 1 / 2 on all.
///
/// A directory is asked for with libsmb2's own SMB2_O_DIRECTORY
/// (`include/smb2/libsmb2.h`), the same bit everywhere, rather than the libc's
/// O_DIRECTORY: that one differs between x86 and ARM Linux, and an ABI Dart
/// cannot name (OpenHarmony's, say) would otherwise take a wrong value
/// without failing.
final class _OpenFlags {
  final int rdonly = 0;
  final int wronly = 1;
  final int creat;
  final int trunc;

  /// SMB2_O_DIRECTORY, which makes smb2_open() ask for a directory.
  final int directory = SMB2_O_DIRECTORY;

  const _OpenFlags({required this.creat, required this.trunc});

  /// glibc, bionic and musl.
  static const _linux = _OpenFlags(creat: 0x40, trunc: 0x200);

  /// Apple's libc.
  static const _darwin = _OpenFlags(creat: 0x200, trunc: 0x400);

  /// The Windows UCRT.
  static const _windows = _OpenFlags(creat: 0x100, trunc: 0x200);

  static _OpenFlags _resolve() => switch (requiredLibcFamily) {
    LibcFamily.linux => _linux,
    LibcFamily.darwin => _darwin,
    LibcFamily.windows => _windows,
  };
}

final _OpenFlags _flags = _OpenFlags._resolve();
