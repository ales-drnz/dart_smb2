// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// The build hook on the platforms that come through forks of Flutter, which
/// pass a target the code_assets types do not describe:
///
/// - Flutter-OH (OpenHarmony and HarmonyOS) writes target_os linux with the
///   arch of the HAP (OhosAssetTarget in its flutter_tools) and passes the
///   OpenHarmony SDK's clang as the C compiler;
/// - flutter-tizen writes linux with arm for the TVs and x64 for the
///   emulator;
/// - flutter-tvos writes tvos with arm64 for the device and the simulator
///   alike (lib/build_targets/tvos_hooks.dart).
library;

import 'dart:convert';
import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:test/test.dart';

import '../../hook/build.dart' as hook;

/// The C compiler Flutter-OH passes: `cCompilerConfigOhos` finds it at
/// `<sdk>/<version>/openharmony/native/llvm/bin/clang`.
const _ohosBin = '/opt/ohos-sdk/default/openharmony/native/llvm/bin';
const _gccBin = '/usr/bin';

/// The hook input of a build for [arch], with the C compiler of [bin] when
/// given, the user [defines], and target_os [os] written raw.
Map<String, Object?> _inputJson(
  Directory tmp,
  String os,
  Architecture arch, {
  String? bin,
  Map<String, Object> defines = const {},
}) {
  final builder = BuildInputBuilder()
    ..setupShared(
      packageRoot: Directory.current.uri,
      packageName: 'dart_smb2',
      outputFile: tmp.uri.resolve('output.json'),
      outputDirectoryShared: tmp.uri.resolve('shared/'),
      userDefines: defines.isEmpty
          ? null
          : PackageUserDefines(
              workspacePubspec: PackageUserDefinesSource(
                defines: defines,
                basePath: tmp.uri,
              ),
            ),
    )
    ..config.setupBuild(linkingEnabled: false);
  CodeAssetExtension(
    targetArchitecture: arch,
    targetOS: OS.linux,
    linkModePreference: LinkModePreference.dynamic,
    cCompiler: bin == null
        ? null
        : CCompilerConfig(
            compiler: Uri.file('$bin/${bin == _ohosBin ? 'clang' : 'gcc'}'),
            archiver: Uri.file('$bin/${bin == _ohosBin ? 'llvm-ar' : 'ar'}'),
            linker: Uri.file('$bin/${bin == _ohosBin ? 'ld.lld' : 'ld'}'),
          ),
  ).setupBuildInput(builder);
  final json = builder.build().json..['out_dir'] = tmp.uri.toFilePath();
  final code =
      ((json['config']! as Map)['extensions']! as Map)['code_assets']!
          as Map<String, Object?>;
  code['target_os'] = os;
  return json;
}

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('dart_smb2_platforms_');
  });
  tearDown(() => tmp.delete(recursive: true));

  ({String asset, String fileName, String? appleSlice}) target(
    String os,
    Architecture arch, {
    String? bin,
    Map<String, Object> defines = const {},
  }) => hook.targetFor(
    BuildInput(_inputJson(tmp, os, arch, bin: bin, defines: defines)),
  );

  Matcher fails<T>(String text) =>
      throwsA(isA<T>().having((e) => '$e', 'message', contains(text)));

  group('OHOS', () {
    test('the SDK clang on arm64 and x64 takes the OHOS assets', () {
      expect(
        target('linux', Architecture.arm64, bin: _ohosBin).asset,
        'libsmb2_ohos-arm64-v8a.so',
      );
      expect(
        target('linux', Architecture.x64, bin: _ohosBin).asset,
        'libsmb2_ohos-x86_64.so',
      );
      expect(
        target('linux', Architecture.arm64, bin: _ohosBin).fileName,
        'libdart_smb2.so',
      );
    });

    test('a target OS of ohos is OHOS without the SDK clang', () {
      expect(
        target('ohos', Architecture.arm64).asset,
        'libsmb2_ohos-arm64-v8a.so',
      );
    });

    test('ohos: true without a compiler is OHOS', () {
      expect(
        target('linux', Architecture.x64, defines: {'ohos': true}).asset,
        'libsmb2_ohos-x86_64.so',
      );
    });

    test('ohos: false over the SDK clang is the desktop', () {
      expect(
        target(
          'linux',
          Architecture.x64,
          bin: _ohosBin,
          defines: {'ohos': false},
        ).asset,
        'libsmb2_linux-x86_64.so',
      );
    });

    test('a desktop gcc is not OHOS', () {
      expect(
        target('linux', Architecture.arm64, bin: _gccBin).asset,
        'libsmb2_linux-aarch64.so',
      );
      expect(
        target('linux', Architecture.x64, bin: _gccBin).asset,
        'libsmb2_linux-x86_64.so',
      );
    });

    test('32-bit arm has no OHOS asset, and is not taken for Tizen', () {
      expect(
        () => target('linux', Architecture.arm, bin: _ohosBin),
        fails<UnsupportedError>('no libsmb2 for ohos'),
      );
    });

    test('the define counts only where Flutter-OH builds', () {
      expect(
        target('android', Architecture.arm64, defines: {'ohos': true}).asset,
        'libsmb2_android-arm64-v8a.so',
      );
    });

    test('a define that is not a boolean fails', () {
      expect(
        () => target('linux', Architecture.arm64, defines: {'ohos': 'yes'}),
        fails<ArgumentError>('the ohos user define is true or false'),
      );
    });

    test('an OHOS build found from its compiler ignores tizen', () {
      expect(
        target(
          'linux',
          Architecture.arm64,
          bin: _ohosBin,
          defines: {'tizen': true},
        ).asset,
        'libsmb2_ohos-arm64-v8a.so',
      );
      expect(
        target('ohos', Architecture.x64, defines: {'tizen': true}).asset,
        'libsmb2_ohos-x86_64.so',
      );
    });

    test('Tizen and OHOS together fail', () {
      expect(
        () => target(
          'linux',
          Architecture.x64,
          defines: {'ohos': true, 'tizen': true},
        ),
        fails<ArgumentError>('Tizen or for OHOS, not both'),
      );
    });
  });

  group('Tizen', () {
    test('arm is a TV and takes the armv7l asset by itself', () {
      expect(
        target('linux', Architecture.arm).asset,
        'libsmb2_tizen-armv7l.so',
      );
    });

    test('tizen: false keeps arm off Tizen, which Linux has no asset for', () {
      expect(
        () => target('linux', Architecture.arm, defines: {'tizen': false}),
        fails<UnsupportedError>('no libsmb2 for linux'),
      );
    });

    test('x64 is the emulator only with tizen: true', () {
      expect(
        target('linux', Architecture.x64, defines: {'tizen': true}).asset,
        'libsmb2_tizen-x86_64.so',
      );
      expect(
        target('linux', Architecture.x64, defines: {'tizen': false}).asset,
        'libsmb2_linux-x86_64.so',
      );
    });

    test('arm64 has no Tizen asset', () {
      expect(
        () => target('linux', Architecture.arm64, defines: {'tizen': true}),
        fails<UnsupportedError>('no libsmb2 for tizen'),
      );
    });

    test('a define that is not a boolean fails', () {
      expect(
        () => target('linux', Architecture.x64, defines: {'tizen': 1}),
        fails<ArgumentError>('the tizen user define is true or false'),
      );
    });
  });

  group('tvOS', () {
    test('the device slice by default', () {
      final t = target('tvos', Architecture.arm64);
      expect(t.asset, 'libsmb2_tvos.xcframework.zip');
      expect(t.fileName, 'libdart_smb2');
      expect(t.appleSlice, 'tvos-arm64');
    });

    test('the simulator slice with tvos_simulator: true', () {
      final t = target(
        'tvos',
        Architecture.arm64,
        defines: {'tvos_simulator': true},
      );
      expect(t.appleSlice, 'tvos-arm64_x86_64-simulator');
    });

    test('x64 takes the simulator slice, the only one with x64', () {
      expect(
        target('tvos', Architecture.x64).appleSlice,
        'tvos-arm64_x86_64-simulator',
      );
      expect(
        target(
          'tvos',
          Architecture.x64,
          defines: {'tvos_simulator': false},
        ).appleSlice,
        'tvos-arm64',
      );
    });

    test('a define that is not a boolean fails', () {
      expect(
        () => target(
          'tvos',
          Architecture.arm64,
          defines: {'tvos_simulator': 'yes'},
        ),
        fails<ArgumentError>('the tvos_simulator user define'),
      );
    });
  });

  test('an OS without libsmb2 fails by name', () {
    expect(
      () => target('fuchsia', Architecture.arm64),
      fails<UnsupportedError>('no libsmb2 for fuchsia'),
    );
  });

  test('every new asset has a row in the checksum table', () {
    final pinned = File('hook/build.dart').readAsStringSync();
    for (final asset in [
      'libsmb2_ohos-arm64-v8a.so',
      'libsmb2_ohos-x86_64.so',
      'libsmb2_tizen-armv7l.so',
      'libsmb2_tizen-x86_64.so',
      'libsmb2_tvos.xcframework.zip',
    ]) {
      final row = RegExp("'${RegExp.escape(asset)}':\\s*'[0-9a-f]*'");
      expect(row.hasMatch(pinned), isTrue, reason: asset);
    }
  });

  test('an OHOS build bundles the local OHOS asset', () async {
    final local = Directory('${tmp.path}/release')..createSync();
    File('${local.path}/libsmb2_ohos-arm64-v8a.so').writeAsBytesSync([1, 2]);
    final json = _inputJson(
      tmp,
      'linux',
      Architecture.arm64,
      bin: _ohosBin,
      defines: {'libsmb2': local.path},
    );
    final config = File('${tmp.path}/input.json')
      ..writeAsStringSync(jsonEncode(json));
    await hook.main(['--config=${config.path}']);
    final output = BuildOutput(
      jsonDecode(File('${tmp.path}/output.json').readAsStringSync())
          as Map<String, Object?>,
    );
    final asset = output.assets.code.single;
    expect(asset.id, 'package:dart_smb2/libsmb2');
    expect(File.fromUri(asset.file!).readAsBytesSync(), [1, 2]);
    expect(asset.file!.pathSegments.last, 'libdart_smb2.so');
  });
}
