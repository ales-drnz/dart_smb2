// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The libsmb2 context of a connection: the release check, the credentials
/// and the connect.
part of '../smb2_client.dart';

/// [timeout] in the whole seconds libsmb2 counts, rounded up so a short
/// timeout stays one; 0 for none.
int _seconds(Duration timeout) =>
    timeout > Duration.zero ? (timeout.inMilliseconds + 999) ~/ 1000 : 0;

/// Why the libsmb2 this isolate loaded cannot serve the package, or `null`
/// when it is a build of [libsmb2Release]. Read once per isolate, before
/// its first context: the bindings hold the API of the pinned release only.
final Smb2Exception? _libsmb2Refusal = _checkLibsmb2();

Smb2Exception? _checkLibsmb2() {
  String? release;
  ArgumentError? cause;
  try {
    loadWebosLibsmb2();
    final p = smb2_scripts_release();
    if (p != nullptr) release = p.cast<Utf8>().toDartString();
    // @Native throws an ArgumentError when the symbol does not resolve: a
    // libsmb2 that is not a build of libsmb2-scripts, or one older than r11.
    // ignore: avoid_catching_errors
  } on ArgumentError catch (e) {
    cause = e;
  }
  final why = libsmb2Mismatch(release);
  return why == null
      ? null
      : Smb2Exception(why, type: Smb2ErrorType.notSupported, cause: cause);
}

/// The user name to log on with: empty for an anonymous logon, which is how
/// libsmb2 is asked for one. Without a password the logon is anonymous,
/// whatever the user. A password without a user is refused: libsmb2 would
/// drop it and log on anonymously.
String _logonUser(String? user, String? password) {
  if (password == null) return '';
  if (password.isNotEmpty && (user == null || user.isEmpty)) {
    throw const Smb2Exception(
      'A password needs a user: connect without either for guest access',
      type: Smb2ErrorType.accessDenied,
    );
  }
  return user ?? '';
}

/// A context to log on with [user], from [_logonUser].
Pointer<smb2_context> _newContext({
  required String user,
  String? password,
  String? domain,
  required Duration timeout,
}) {
  if (_libsmb2Refusal case final refusal?) throw refusal;
  final ctx = smb2_init_context();
  if (ctx == nullptr) {
    // Out of memory, or no random source for the client challenge and the
    // nonces: libsmb2 fails rather than fall back to a weak one.
    throw const Smb2Exception(
      'Cannot create an SMB2 context: out of memory, or the system random '
      'source is not available',
    );
  }
  using((arena) {
    // An empty password is a real one for a named user: some servers have
    // accounts without a password and refuse an anonymous logon.
    if (password != null && user.isNotEmpty) {
      smb2_set_password(ctx, password.toNativeUtf8(allocator: arena).cast());
    }
    if (domain != null && domain.isNotEmpty) {
      smb2_set_domain(ctx, domain.toNativeUtf8(allocator: arena).cast());
    }
  });
  if (timeout > Duration.zero) smb2_set_timeout(ctx, _seconds(timeout));
  return ctx;
}

void _connectContext(
  Pointer<smb2_context> ctx, {
  required String host,
  required String share,
  required String user,
  required bool signing,
}) {
  // libsmb2 would refuse it as a wrong parameter.
  if (signing && user.isEmpty) {
    throw const Smb2Exception(
      'An anonymous session has no key to sign with',
      type: Smb2ErrorType.accessDenied,
    );
  }
  using((arena) {
    final rc = smb2_connect_share(
      ctx,
      host.toNativeUtf8(allocator: arena).cast(),
      share.toNativeUtf8(allocator: arena).cast(),
      // Overrides libsmb2's default user, the local login name.
      user.toNativeUtf8(allocator: arena).cast(),
    );
    if (rc < 0) {
      throw _error(ctx, 'Cannot connect to //$host/$share', rc: rc);
    }
  });
}
