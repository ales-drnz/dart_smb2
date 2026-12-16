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
/// Ahead of libsmb2-r19: smb2_set_interrupt_fd, what lets a cancellation
/// interrupt the call of a sync worker, and smb2_open_read, a handle and
/// its first bytes in one round trip.
const libsmb2Ahead = <String>{'smb2_set_interrupt_fd', 'smb2_open_read'};
