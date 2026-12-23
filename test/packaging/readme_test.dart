// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The version the README shows, against pubspec.yaml.
library;

import 'dart:io';

import 'package:test/test.dart';

void main() {
  final version = RegExp(r'^version: (\S+)$', multiLine: true)
      .firstMatch(
        File('pubspec.yaml').readAsStringSync().replaceAll('\r\n', '\n'),
      )!
      .group(1)!;

  // A checkout on Windows can have CRLF.
  String read(String path) =>
      File(path).readAsStringSync().replaceAll('\r\n', '\n');

  test('the install snippet and the CHANGELOG name the version', () {
    expect(read('README.md'), contains('\n  dart_smb2: ^$version\n'));
    expect(read('CHANGELOG.md'), startsWith('## [$version] - '));
  });

  // The badge is a picture: it is redrawn at every release.
  test('the version badge shows the version', () {
    expect(
      File('imgs/figures/badge_pub.svg').readAsStringSync(),
      contains('aria-label="pub $version"'),
    );
    expect(read('README.md'), contains('alt="pub $version"'));
  });

  test('every figure the pages load is in the repository', () {
    final pages = [
      File('README.md'),
      ...Directory('doc').listSync().whereType<File>(),
    ].where((f) => f.path.endsWith('.md'));
    final loaded = {
      for (final page in pages)
        for (final m in RegExp(
          r'dart_smb2/main/(imgs/[\w./-]+)',
        ).allMatches(page.readAsStringSync()))
          m.group(1)!,
    };
    expect(loaded, isNotEmpty);
    expect(loaded.where((path) => !File(path).existsSync()), isEmpty);
  });
}
