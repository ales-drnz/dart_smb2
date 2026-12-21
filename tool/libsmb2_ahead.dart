// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Functions bound ahead of the pinned release: bound in
/// lib/src/ffi/libsmb2.g.dart and listed in libsmb2-scripts'
/// verify/symbols.txt, but not in the verified list of the release the
/// hook pins. tool/ffigen.dart binds them even against that release's
/// symbols.txt (the CI regenerates the bindings at the pinned commit), and
/// tool/bindings_drift.dart allows them. A function patched in and in no
/// released binary yet needs a run-time check that the libsmb2 loaded has
/// it.
///
/// At libsmb2-r19: the async calls of the pipelined workers' listings,
/// opens, closes, whole-file reads and writes. Its binaries export them
/// already (upstream's export list has them), so no run-time check is
/// needed; r20 lists them.
const libsmb2Ahead = <String>{
  'smb2_opendir_async',
  'smb2_open2_async',
  'smb2_open_read_async',
  'smb2_read_file_async',
  'smb2_close_async',
  'smb2_pwrite_async',
  'smb2_write_file_async',
};
