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
/// smb2_lseek is upstream API that every binary exports already
/// (libsmb2-scripts' verify/exports.txt): only the verified list of
/// libsmb2-r14 does not name it, so no run-time check is needed. It leaves
/// this set with the next release.
const libsmb2Ahead = <String>{'smb2_lseek'};
