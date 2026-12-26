// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// webOS through flutter-webos, which runs no build hook: the package is an
/// FFI plugin there, and webos/CMakeLists.txt bundles the pinned libsmb2 of
/// the Tizen TVs as lib/libdart_smb2_webos.so.
library;

import 'dart:convert';
import 'dart:io';

import 'package:dart_smb2/src/ffi/webos.dart';
import 'package:dart_smb2/src/libsmb2_release.dart';
import 'package:test/test.dart';

void main() {
  // A checkout on Windows can have CRLF.
  String read(String path) =>
      File(path).readAsStringSync().replaceAll('\r\n', '\n');

  final cmake = read('webos/CMakeLists.txt');

  test('webOS is an FFI plugin of the package', () {
    expect(
      read('pubspec.yaml'),
      contains('      webos:\n        ffiPlugin: true\n'),
    );
  });

  test('the webOS CMake file pins the release and its SHA-256', () {
    final manifest =
        jsonDecode(File('tool/libsmb2_manifest.json').readAsStringSync())
            as Map<String, dynamic>;
    final sha =
        (manifest['assets'] as Map<String, dynamic>)['libsmb2_tizen-armv7l.so'];
    expect(
      cmake,
      contains('set(DART_SMB2_RELEASE "libsmb2-$libsmb2Release")\n'),
    );
    expect(cmake, contains('set(DART_SMB2_SHA256 "$sha")\n'));
    // And refuses a download that is another file.
    expect(cmake, contains(r'EXPECTED_HASH SHA256=${DART_SMB2_SHA256}'));
  });

  test('webos ships with the package', () {
    expect(
      File('.pubignore').readAsLinesSync().where(
        (l) => RegExp(r'^/?webos(/.*)?$').hasMatch(l.trim()),
      ),
      isEmpty,
    );
  });

  group('the library of the app', () {
    String? find({bool isLinux = true, bool exists = true}) => webosLibsmb2(
      isLinux: isLinux,
      executable: '/media/app/runner',
      exists: (_) => exists,
    );

    test('is beside the executable, under a name of its own', () {
      expect(find(), '/media/app/lib/libdart_smb2_webos.so');
    });

    test('is not looked for elsewhere, or when it is not there', () {
      expect(find(isLinux: false), isNull);
      expect(find(exists: false), isNull);
    });

    test('that cannot load says why', () {
      expect(
        () => loadGlobally('/no/such/libdart_smb2_webos.so'),
        throwsA(
          isA<ArgumentError>().having(
            (e) => '$e',
            'message',
            contains('/no/such/libdart_smb2_webos.so'),
          ),
        ),
      );
    }, testOn: 'linux');
  });

  // flutter-webos builds for arm, the TVs, and for arm64 with
  // --target-arch arm64, which has no libsmb2.
  group('webos/CMakeLists.txt configured as flutter-webos does', () {
    late Directory tmp;

    setUp(() => tmp = Directory.systemTemp.createTempSync('smb2_webos_'));
    tearDown(() => tmp.deleteSync(recursive: true));

    ProcessResult? configure(String platform, {bool directory = false}) {
      final root = Directory.current.path.replaceAll(r'\', '/');
      final lib = File('${tmp.path}/libsmb2_tizen-armv7l.so')
        ..writeAsStringSync('libsmb2');
      File('${tmp.path}/CMakeLists.txt').writeAsStringSync('''
cmake_minimum_required(VERSION 3.10)
project(app LANGUAGES NONE)
add_subdirectory("$root/webos" plugin)
message(STATUS "BUNDLED=\${dart_smb2_bundled_libraries}")
''');
      try {
        return Process.runSync(
          'cmake',
          [
            '-S',
            tmp.path,
            '-B',
            '${tmp.path}/build',
            '-DFLUTTER_TARGET_PLATFORM=$platform',
          ],
          environment: {'DART_SMB2_LIBSMB2': directory ? tmp.path : lib.path},
        );
      } on ProcessException {
        if (Platform.environment['CI'] == 'true' && Platform.isLinux) rethrow;
        markTestSkipped('no cmake on this machine');
        return null;
      }
    }

    for (final directory in [false, true]) {
      test('arm bundles the library of a ${directory ? 'folder' : 'file'}', () {
        final run = configure('webos-arm', directory: directory);
        if (run == null) return;
        expect(run.exitCode, 0, reason: '${run.stdout}${run.stderr}');
        expect(
          '${run.stdout}',
          matches(RegExp(r'BUNDLED=.*libdart_smb2_webos\.so')),
        );
      });
    }

    test('arm64 fails and names what to build', () {
      final run = configure('webos-arm64');
      if (run == null) return;
      expect(run.exitCode, isNot(0));
      expect('${run.stderr}', contains('--target-arch arm'));
    });
  });
}
