// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

// Build hook: fetches the libsmb2 binary for the target from the
// libsmb2-<release> GitHub release, checks its SHA-256 and bundles it as the
// code asset `package:dart_smb2/libsmb2`, which lib/src/ffi/libsmb2.g.dart
// binds with @Native. One script for every platform and for plain Dart as
// well as Flutter.
//
// Offline builds and custom binaries: point the app at a local copy with
//
//   hooks:
//     user_defines:
//       dart_smb2:
//         libsmb2: path/to/libsmb2
//
// in the app's pubspec. A directory holds files named like the release
// assets (libsmb2_android-arm64-v8a.so, libsmb2_ios.xcframework.zip, ...),
// such as libsmb2-scripts' release_builds/, and each target takes its own.
// A single file is bundled for every target, so it only suits a build for
// one target and architecture. Local files are bundled as they are, without
// a checksum, and must be builds of libsmb2-scripts at the release pinned
// below (libsmb2Release in lib/src/libsmb2_release.dart, which
// tool/bindings_drift.dart holds to _release): with any other, or upstream
// libsmb2, connecting fails with an Smb2Exception of type notSupported.
//
// Three platforms come through forks of Flutter, which pass the hook a
// target the code_assets types do not describe, so it is read raw:
//
// - OpenHarmony and HarmonyOS (OHOS), through Flutter-OH
//   (https://gitcode.com/CPF-Flutter/flutter_flutter), write target_os
//   linux, or ohos, with the arch of the HAP, and pass the clang of the
//   OpenHarmony SDK as the C compiler. That clang, or target_os ohos, makes
//   the build OHOS: it takes the libsmb2_ohos assets, built against the
//   SDK's musl. `ohos: true` or `ohos: false` says it outright.
// - Tizen, through flutter-tizen (https://github.com/flutter-tizen), writes
//   linux with the arch of the Tizen build: arm for the TVs, which Flutter's
//   Linux desktop never builds, takes libsmb2_tizen-armv7l.so by itself
//   unless `tizen: false` says otherwise; x64, the TV emulator, needs
//   `tizen: true` to tell it from a desktop build, and the app's Linux
//   desktop build then takes the Tizen library too. An OHOS build ignores
//   `tizen`, so an app can set it and still build for HarmonyOS.
// - tvOS, through flutter-tvos (https://fluttertv.dev) on Flutter 3.50 or
//   later, writes target_os tvos with arm64 for the device and the
//   simulator alike, and installs the code asset as a framework. The device
//   slice is the default, the simulator's with `tvos_simulator: true` or for
//   an x64 build, which only the simulator slice has.
//
//   hooks:
//     user_defines:
//       dart_smb2:
//         tizen: true

import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:hooks/hooks.dart';
import 'package:meta/meta.dart';

const _release = 'libsmb2-r21';

/// The Android API level the release's libraries are built for.
const _androidMinApi = 24;
const _baseUrl =
    'https://github.com/ales-drnz/dart_smb2/releases/download/$_release';

/// SHA-256 of every release asset, from the release's manifest.json
/// (tool/update_libsmb2.sh writes this table). An empty entry is a release
/// not published yet: the hook then needs hooks.user_defines.dart_smb2.libsmb2.
const _sha256 = <String, String>{
  'libsmb2_android-arm64-v8a.so':
      '6e17a73129c232053e4f9582551bbe52c3aaa1d3901230cd85cadb3f5b4f2f49',
  'libsmb2_android-armeabi-v7a.so':
      '41d7e9ee7843821628301ba21ea9b664cd69c1ba69cfe0010a5df9f99af49e0c',
  'libsmb2_android-x86_64.so':
      '0c8730b549835884f347595b30ed33e2748a56c18ccefd7b9b74084bf096dd60',
  'libsmb2_ios.xcframework.zip':
      '984cf9e87415b76dae1277d550fadcacbc5a28140464208fd0f0c00a357bf593',
  'libsmb2_linux-aarch64.so':
      'd3b5b63d884a53f8ffcbc1d931be8412f77731fd6e05404ac24cb9df61dc7d2e',
  'libsmb2_linux-x86_64.so':
      '08f228188d352389b2009f98f9345618bfc24884bb0592a9e2a899bf00783c20',
  'libsmb2_macos.xcframework.zip':
      '4d8775a82e1d8378d0cab663e0e605c921dd6d9d1a2518c4ca472f138d7f2538',
  'libsmb2_ohos-arm64-v8a.so':
      '53e0f1a1290b1d9b4068773a7c85fab29dada48d0b425f25123abd0a2f76166e',
  'libsmb2_ohos-x86_64.so':
      'baadd6a2fc0494ad839a990453538488d28a0a305ed5d6ebfaafbe86dc376c0b',
  'libsmb2_tizen-armv7l.so':
      '857e6bcca413645ef0d4a6e9c686d3dce5421f17d325bff86f6c62d5c98ed612',
  'libsmb2_tizen-x86_64.so':
      'e1d988c5c1caca76489b4ae4b2990a664c9a238595fd59b69db70c4ba84d2c47',
  'libsmb2_tvos.xcframework.zip':
      '4fb7be758a91c4f123d95783233db2448c2a650531791e21f01a2c9b0cdbe3b8',
  'libsmb2_windows-arm64.dll':
      '81d030db77163588a7280d488f8bc866b401d6eff2d928bb086317668e4449d0',
  'libsmb2_windows-x86_64.dll':
      '8fb056679dd6e3d6819713e12fa1cb3b6fcab62a257db8a346c49e54fc48e16b',
};

Future<void> main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    final target = _Target.of(input);
    final out = File.fromUri(input.outputDirectory.resolve(target.fileName));

    final local = input.userDefines.path('libsmb2');
    if (local != null &&
        !FileSystemEntity.isDirectorySync(local.toFilePath())) {
      // A single file is the finished library, bundled for every target.
      if (!File.fromUri(local).existsSync()) {
        throw StateError(
          'dart_smb2: hooks.user_defines.dart_smb2.libsmb2 points at '
          '${local.toFilePath()}, which does not exist',
        );
      }
      output.dependencies.add(local);
      await File.fromUri(local).copy(out.path);
    } else {
      if (local == null && target.os == 'android') {
        _checkAndroidApi(input.config.code);
      }
      final asset = local == null
          ? await _fetch(target.asset, input.outputDirectoryShared)
          : await _localAsset(local, target.asset);
      if (local != null) output.dependencies.add(asset.uri);
      if (target.appleSlice == null) {
        await asset.copy(out.path);
      } else {
        // A pinned download never changes, so its unpacked copy is kept
        // beside it; a local zip may, so it is unpacked again each build.
        final unpacked = local == null
            ? Directory('${asset.parent.path}/unzipped')
            : Directory.fromUri(input.outputDirectory.resolve('unzipped'));
        if (local != null && unpacked.existsSync()) {
          await unpacked.delete(recursive: true);
        }
        await _extractAppleSlice(
          asset,
          unpacked,
          target,
          target.architecture,
          out,
        );
      }
    }

    output.assets.code.add(
      CodeAsset(
        package: input.packageName,
        name: 'libsmb2',
        linkMode: DynamicLoadingBundled(),
        file: out.uri,
      ),
    );
  });
}

/// Which release asset a target needs, and the file name it is bundled
/// under. The name is the package's own, never `libsmb2`, so it cannot
/// collide with another package's copy of libsmb2 on disk or in the loader
/// (bionic matches a dlopen by name against the libraries already loaded,
/// and the release binaries carry no SONAME). On Apple the file becomes
/// `libdart_smb2.framework/libdart_smb2`.
class _Target {
  const _Target(
    this.os,
    this.architecture,
    this.asset,
    this.fileName, {
    this.appleSlice,
  });

  /// The target OS as the hook input names it (`ohos` for every OHOS
  /// build, whatever Flutter-OH wrote).
  final String os;
  final Architecture architecture;
  final String asset;
  final String fileName;

  /// The xcframework directory holding the slice, on Apple.
  final String? appleSlice;

  static _Target of(BuildInput input) {
    final code = _rawCode(input);
    final os = code['target_os'];
    final archName = code['target_architecture'];
    if (os is! String || archName is! String) {
      throw ArgumentError('dart_smb2: the hook input names no target');
    }
    final arch = Architecture.fromString(archName);
    final tizen = _boolDefine(input, 'tizen');
    final ohos = _isOhos(input, os, code);
    final tvosSimulator = _boolDefine(input, 'tvos_simulator');
    // An OHOS build found from its compiler or target ignores tizen, which
    // the same app may set for the Tizen emulator; only both defines set
    // true contradict each other.
    if ((tizen ?? false) && (_boolDefine(input, 'ohos') ?? false)) {
      throw ArgumentError(
        'dart_smb2: a build is for Tizen or for OHOS, not both',
      );
    }
    Never unsupported(String name) => throw UnsupportedError(
      'dart_smb2: no libsmb2 for $name $arch in $_release',
    );
    _Target elf(String name, String asset) =>
        _Target(name, arch, asset, 'libdart_smb2.so');

    if (ohos) {
      return elf('ohos', switch (arch) {
        Architecture.arm64 => 'libsmb2_ohos-arm64-v8a.so',
        Architecture.x64 => 'libsmb2_ohos-x86_64.so',
        _ => unsupported('ohos'),
      });
    }
    return switch (os) {
      // flutter-tizen writes linux: arm is a TV (Flutter's Linux desktop
      // never builds it) unless the app says otherwise, x64 the TV emulator
      // when the app says so.
      'linux' => elf(os, switch ((arch, tizen)) {
        (Architecture.arm, true || null) => 'libsmb2_tizen-armv7l.so',
        (Architecture.x64, true) => 'libsmb2_tizen-x86_64.so',
        (Architecture.x64, false || null) => 'libsmb2_linux-x86_64.so',
        (Architecture.arm64, false || null) => 'libsmb2_linux-aarch64.so',
        _ => unsupported(tizen ?? false ? 'tizen' : os),
      }),
      'android' => elf(os, switch (arch) {
        Architecture.arm64 => 'libsmb2_android-arm64-v8a.so',
        Architecture.arm => 'libsmb2_android-armeabi-v7a.so',
        Architecture.x64 => 'libsmb2_android-x86_64.so',
        _ => unsupported(os),
      }),
      'windows' => _Target(os, arch, switch (arch) {
        Architecture.x64 => 'libsmb2_windows-x86_64.dll',
        Architecture.arm64 => 'libsmb2_windows-arm64.dll',
        _ => unsupported(os),
      }, 'dart_smb2.dll'),
      'macos' => _Target(
        os,
        arch,
        'libsmb2_macos.xcframework.zip',
        'libdart_smb2',
        appleSlice: 'macos-arm64_x86_64',
      ),
      'ios' => _Target(
        os,
        arch,
        'libsmb2_ios.xcframework.zip',
        'libdart_smb2',
        appleSlice: input.config.code.iOS.targetSdk == IOSSdk.iPhoneSimulator
            ? 'ios-arm64_x86_64-simulator'
            : 'ios-arm64',
      ),
      // flutter-tvos tells the hook nothing about device or simulator, so
      // the app says it, but for x64, which only the simulator slice has; a
      // wrong slice fails its install step by name.
      'tvos' => _Target(
        os,
        arch,
        'libsmb2_tvos.xcframework.zip',
        'libdart_smb2',
        appleSlice: tvosSimulator ?? arch == Architecture.x64
            ? 'tvos-arm64_x86_64-simulator'
            : 'tvos-arm64',
      ),
      _ => unsupported(os),
    };
  }
}

/// The code_assets part of the hook input, read raw: the Flutter forks
/// write target operating systems (ohos, tvos) that the code_assets types
/// the hook resolves may not parse.
Map<String, Object?> _rawCode(BuildInput input) {
  final extensions = input.config.json['extensions'];
  final code = extensions is Map ? extensions['code_assets'] : null;
  return code is Map ? code.cast<String, Object?>() : const {};
}

/// The user define [name], true, false or not set. Anything else fails the
/// build, as a typo would otherwise bundle the wrong library.
bool? _boolDefine(BuildInput input, String name) =>
    switch (input.userDefines[name]) {
      final bool value => value,
      null => null,
      final other => throw ArgumentError(
        'dart_smb2: the $name user define is true or false, not $other',
      ),
    };

/// Whether the build is for OHOS: the ohos user define, or when it is not
/// set, a target OS of ohos or the OpenHarmony SDK's clang
/// (`<sdk>/<version>/openharmony/native/llvm/bin/clang`, which Flutter-OH
/// passes) as the C compiler. The define counts only where Flutter-OH
/// builds, a target OS of linux or ohos: an app that sets it builds for
/// Android or Windows too.
bool _isOhos(BuildInput input, String os, Map<String, Object?> code) {
  final define = _boolDefine(input, 'ohos');
  if (os != 'linux' && os != 'ohos') return false;
  if (define != null) return define;
  if (os == 'ohos') return true;
  final compiler = code['c_compiler'];
  final cc = compiler is Map ? compiler['cc'] : null;
  return cc is String &&
      cc.replaceAll(r'\', '/').contains('/openharmony/native/llvm/bin/');
}

/// The release asset, the bundled file name and the Apple slice [input]
/// takes: what [main] works from, for the tests.
@visibleForTesting
({String asset, String fileName, String? appleSlice}) targetFor(
  BuildInput input,
) {
  final target = _Target.of(input);
  return (
    asset: target.asset,
    fileName: target.fileName,
    appleSlice: target.appleSlice,
  );
}

/// Fails the build of an Android app below the API level the release's
/// libraries are built for; a local build may target a lower one.
void _checkAndroidApi(CodeConfig code) {
  if (code.targetOS != OS.android) return;
  final api = code.android.targetNdkApi;
  if (api < _androidMinApi) {
    throw UnsupportedError(
      'dart_smb2: libsmb2 is built for Android API $_androidMinApi, the app '
      'targets $api: raise minSdk to $_androidMinApi, or build libsmb2 for '
      'API $api and point hooks.user_defines.dart_smb2.libsmb2 at it',
    );
  }
}

/// The release [asset] in the user-defined directory [dir].
Future<File> _localAsset(Uri dir, String asset) async {
  // Resolve inside the directory even when the path has no trailing slash.
  final base = dir.path.endsWith('/') ? dir : dir.replace(path: '${dir.path}/');
  final file = File.fromUri(base.resolve(asset));
  if (!file.existsSync()) {
    throw StateError(
      'dart_smb2: hooks.user_defines.dart_smb2.libsmb2 points at '
      '${dir.toFilePath()}, which has no $asset',
    );
  }
  return file;
}

/// The release [asset], downloaded once into [cacheDir] and reused by every
/// build that asks for the same checksum.
Future<File> _fetch(String asset, Uri cacheDir) => fetchAsset(asset, cacheDir);

/// What [_fetch] does. The tests name a server of their own in [baseUrl],
/// its files in [checksums], and a shorter [retryDelay].
@visibleForTesting
Future<File> fetchAsset(
  String asset,
  Uri cacheDir, {
  String baseUrl = _baseUrl,
  Map<String, String> checksums = _sha256,
  Duration retryDelay = const Duration(seconds: 2),
}) async {
  final expected = checksums[asset];
  if (expected == null || expected.isEmpty) {
    throw StateError(
      'dart_smb2: $_release has no $asset yet: point '
      'hooks.user_defines.dart_smb2.libsmb2 at a build of it',
    );
  }
  final cached = File.fromUri(cacheDir.resolve('$expected/$asset'));
  if (await _matches(cached, expected)) return cached;

  await cached.parent.create(recursive: true);
  // One partial file per build: Flutter can run the hook for two
  // architectures at once, and both would download the same asset.
  final partial = File('${cached.path}.$pid.part');
  try {
    await _download('$baseUrl/$asset', partial, asset, retryDelay);
    if (!await _matches(partial, expected)) {
      throw StateError('dart_smb2: SHA-256 mismatch for $asset from $baseUrl');
    }
    return await partial.rename(cached.path);
  } finally {
    if (partial.existsSync()) await partial.delete();
  }
}

/// Copies the libsmb2 binary of the xcframework slice, unpacked from [zip]
/// into [dir], into [out], thinned to [arch] when the slice is universal:
/// Flutter runs the hook once per architecture and merges the results
/// itself.
Future<void> _extractAppleSlice(
  File zip,
  Directory dir,
  _Target target,
  Architecture arch,
  File out,
) async {
  final framework =
      '${dir.path}/libsmb2.xcframework/${target.appleSlice}/libsmb2.framework';
  if (!dir.existsSync()) {
    // Unpack beside it and rename into place, so an interrupted unzip
    // never leaves a half directory that a later build would trust.
    await dir.parent.create(recursive: true);
    final staging = await dir.parent.createTemp('unzip-');
    try {
      await _run('unzip', ['-q', zip.path, '-d', staging.path]);
      try {
        await staging.rename(dir.path);
      } on FileSystemException {
        // Another build unpacked the same zip first; its copy is identical.
      }
    } finally {
      // Still there when the rename lost that race, or when unzip failed.
      if (staging.existsSync()) await staging.delete(recursive: true);
    }
  }
  // A macOS framework keeps its binary under Versions/; follow the link.
  final binary = await File('$framework/libsmb2').resolveSymbolicLinks();
  final lipoArch = switch (arch) {
    Architecture.arm64 => 'arm64',
    Architecture.x64 => 'x86_64',
    _ => throw UnsupportedError('dart_smb2: no Apple slice for $arch'),
  };
  final archs = (await _run('lipo', ['-archs', binary])).trim().split(' ');
  if (archs.length == 1) {
    if (archs.single != lipoArch) {
      throw StateError(
        'dart_smb2: $binary is ${archs.single}, the build wants $lipoArch',
      );
    }
    await File(binary).copy(out.path);
  } else {
    await _run('lipo', [binary, '-thin', lipoArch, '-output', out.path]);
  }
}

Future<bool> _matches(File file, String sha256Hex) async {
  if (!file.existsSync()) return false;
  final digest = await sha256.bind(file.openRead()).first;
  return digest.toString() == sha256Hex;
}

/// Downloads [url] to [target], in up to three attempts, [retryDelay] and
/// twice that apart: 2 and 4 seconds. Each attempt gets 30 seconds to connect, 60 seconds to get an
/// answer (a proxy tunnel included) and 60 seconds without data in the
/// transfer, so a network that answers nothing fails the build instead of
/// hanging it. A client error other than 408 and 429 is not retried.
Future<void> _download(
  String url,
  File target,
  String asset,
  Duration retryDelay,
) async {
  const step = Duration(seconds: 60);
  Object? lastError;
  for (var attempt = 1; attempt <= 3; attempt++) {
    if (attempt > 1) {
      await Future<void>.delayed(retryDelay * (1 << (attempt - 2)));
    }
    final client = HttpClient()
      ..findProxy = HttpClient.findProxyFromEnvironment
      ..connectionTimeout = const Duration(seconds: 30);
    try {
      final response = await client
          .getUrl(Uri.parse(url))
          .then((request) => request.close())
          .timeout(step);
      final status = response.statusCode;
      if (status != HttpStatus.ok) {
        lastError = HttpException('HTTP $status for $url');
        final retry = status >= 500 || status == 408 || status == 429;
        if (!retry) break;
        continue;
      }
      // Not pipe(), which leaves the file open when the transfer fails.
      final sink = target.openWrite();
      try {
        await sink.addStream(response.timeout(step));
      } finally {
        await sink.close();
      }
      return;
    } on Exception catch (e) {
      lastError = e;
    } finally {
      client.close(force: true);
    }
  }
  throw StateError(
    'dart_smb2: cannot download $asset from $url ($lastError). To build '
    'offline, point hooks.user_defines.dart_smb2.libsmb2 at a local copy '
    'of the release (see MIGRATION.md).',
  );
}

Future<String> _run(String executable, List<String> arguments) async {
  final result = await Process.run(executable, arguments);
  if (result.exitCode != 0) {
    throw ProcessException(
      executable,
      arguments,
      '${result.stderr}',
      result.exitCode,
    );
  }
  return result.stdout as String;
}
