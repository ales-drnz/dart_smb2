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
/// At libsmb2-r15: the server-side copy, which every r15 binary exports
/// (it is upstream's, in verify/exports.txt) but symbols.txt does not list
/// yet.
const libsmb2Ahead = <String>{'smb2_request_resume_key', 'smb2_copychunk'};
