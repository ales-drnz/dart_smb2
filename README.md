# dart_smb2

#### SMB2/3 client for Dart and Flutter.

[![](https://img.shields.io/pub/v/dart_smb2.svg?style=for-the-badge&logo=dart&logoColor=white)](https://pub.dev/packages/dart_smb2)
[![](https://img.shields.io/badge/libsmb2-r21-orange.svg?style=for-the-badge)](https://github.com/ales-drnz/libsmb2-scripts)
[![](https://img.shields.io/badge/license-BSD--3--Clause-blue.svg?style=for-the-badge)](LICENSE)
[![](https://img.shields.io/github/stars/ales-drnz/dart_smb2?style=for-the-badge&logo=github&logoColor=white)](https://github.com/ales-drnz/dart_smb2)
[![](https://img.shields.io/discord/1485588004029333516?style=for-the-badge&logo=discord&logoColor=white)](https://discord.gg/g2Qf4Mq9MP)
[![](https://img.shields.io/badge/Patreon-F96854?style=for-the-badge&logo=patreon&logoColor=white)](https://www.patreon.com/cw/ales_drnz)
[![](https://img.shields.io/badge/Buy%20Me%20a%20Coffee-FFDD00?style=for-the-badge&logo=buy-me-a-coffee&logoColor=black)](https://www.buymeacoffee.com/ales.drnz)

<table>
<tr>
<td valign="middle" width="90"><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/dart_smb2.png" width="70" alt="logo"></td>
<td valign="middle"><code>dart_smb2</code> is a Dart client for SMB2 and SMB3 file shares, built on libsmb2. It lists, reads, streams, downloads and writes files on Samba, Windows and NAS shares from worker isolates that reconnect on their own.</td>
</tr>
</table>

---

## Features

<table>
<tr>
<td valign="middle" width="48"><img src="https://raw.githubusercontent.com/ales-drnz/svg-icons/main/png/package.png" width="32"></td>
<td valign="middle" width="45%"><b>libsmb2 included</b><br>no Flutter plugin and nothing to install: a build hook bundles libsmb2 for Android, iOS, Linux, macOS, Windows, HarmonyOS, Tizen and tvOS, checked against pinned SHA-256s.</td>
<td valign="middle" width="48"><img src="https://raw.githubusercontent.com/ales-drnz/svg-icons/main/png/layers.png" width="32"></td>
<td valign="middle" width="45%"><b>Worker isolates</b><br><a href="https://pub.dev/documentation/dart_smb2/latest/topics/Connection-topic.html"><code>Smb2Pool</code></a> runs one connection per isolate and sends each call to the least busy one; the UI isolate never waits on the network.</td>
</tr>
<tr>
<td valign="middle"><img src="https://raw.githubusercontent.com/ales-drnz/svg-icons/main/png/activity.png" width="32"></td>
<td valign="middle"><b>Reconnects</b><br>a dropped connection is <a href="https://pub.dev/documentation/dart_smb2/latest/topics/Errors%20and%20cancellation-topic.html">reconnected once</a> for every caller, the call repeated when that is safe, and open files reopened.</td>
<td valign="middle"><img src="https://raw.githubusercontent.com/ales-drnz/svg-icons/main/png/download.png" width="32"></td>
<td valign="middle"><b>Streaming, downloads and uploads</b><br><a href="https://pub.dev/documentation/dart_smb2/latest/topics/Reading%20and%20writing-topic.html"><code>streamFile()</code></a> reads ahead while you play; <a href="https://pub.dev/documentation/dart_smb2/latest/topics/Reading%20and%20writing-topic.html"><code>downloadToFile()</code></a> and <code>uploadFile()</code> report their progress and never leave a half-written file in place.</td>
</tr>
<tr>
<td valign="middle"><img src="https://raw.githubusercontent.com/ales-drnz/svg-icons/main/png/zap.png" width="32"></td>
<td valign="middle"><b>Cancellation</b><br>every call on a connected pool but the closing ones takes an <a href="https://pub.dev/documentation/dart_smb2/latest/topics/Errors%20and%20cancellation-topic.html"><code>Smb2CancelToken</code></a>, the same as dart_plex's and dart_jellyfin's.</td>
<td valign="middle"><img src="https://raw.githubusercontent.com/ales-drnz/svg-icons/main/png/triangle-alert.png" width="32"></td>
<td valign="middle"><b>Typed errors</b><br>every failure is a <a href="https://pub.dev/documentation/dart_smb2/latest/topics/Errors%20and%20cancellation-topic.html"><code>Smb2Exception</code></a> classified from the server's NT status: auth, not found, network, transient, cancelled.</td>
</tr>
<tr>
<td valign="middle"><img src="https://raw.githubusercontent.com/ales-drnz/svg-icons/main/png/cpu.png" width="32"></td>
<td valign="middle"><b>No extra copies</b><br>reads land in native buffers that reach your isolate without a copy.</td>
<td valign="middle"><img src="https://raw.githubusercontent.com/ales-drnz/svg-icons/main/png/key-round.png" width="32"></td>
<td valign="middle"><b>SMB3 security</b><br>NTLM sign-in, <a href="https://pub.dev/documentation/dart_smb2/latest/topics/Connection-topic.html">AES-GCM encryption and signing</a>, and the dialect you choose, up to SMB 3.1.1.</td>
</tr>
<tr>
<td valign="middle"><img src="https://raw.githubusercontent.com/ales-drnz/svg-icons/main/png/folder.png" width="32"></td>
<td valign="middle"><b>Files and directories</b><br>listings with metadata, recursive listings, <code>mkdir -p</code> and <code>rm -r</code>, copies, renames that replace, links, directory watches, timestamps and share enumeration.</td>
<td valign="middle"><img src="https://raw.githubusercontent.com/ales-drnz/svg-icons/main/png/terminal.png" width="32"></td>
<td valign="middle"><b>Synchronous client</b><br><a href="https://pub.dev/documentation/dart_smb2/latest/topics/Synchronous%20client-topic.html"><code>Smb2Client</code></a>, the client the workers run, for code that manages its own isolates.</td>
</tr>
</table>

---

## Getting started

```yaml
dependencies:
  dart_smb2: ^0.7.1
```

The build downloads the libsmb2 binary for each target and checks its SHA-256, so the first build needs network access.

| Platform | Minimum | Architectures | Size |
| :--- | :--- | :--- | :---: |
| Android | 7.0 (SDK 24) | arm64-v8a, armeabi-v7a, x86_64 | 2.4, 1.8, 3.3 MB |
| iOS | 13.0 | arm64, x86_64 | 1.4, 2.3 MB |
| macOS | 10.15 | arm64, x86_64 | 1.4, 2.3 MB |
| tvOS | 13.0 | arm64, simulator arm64 and x86_64 | 1.4, 2.3 MB |
| Tizen | 6.0 (TVs from 2021) | armv7l, emulator x86_64 | 1.3, 3.3 MB |
| HarmonyOS | API 12 (HarmonyOS 5.0), OpenHarmony | arm64-v8a, x86_64 | 2.1, 3.0 MB |
| Windows | 10 | arm64, x86_64 | 1.8, 2.9 MB |
| Linux | glibc 2.31 (Ubuntu 20.04, Debian 11) | aarch64, x86_64 | 2.6, 3.6 MB |

Each library carries OpenSSL's libcrypto, linked in for SMB3 encryption with AES-GCM: that is most of its size.

The package needs Dart 3.10 or later, and Flutter 3.47 or later in a Flutter app (Flutter-OH from 3.41.9, below). It is a plain Dart package: command-line tools and servers use it as well.

HarmonyOS, Tizen and tvOS are built with forks of Flutter, whose builds run the same hook:

- **HarmonyOS** and OpenHarmony: [Flutter-OH](https://gitcode.com/CPF-Flutter/flutter_flutter) 3.41.9 or later. The hook knows the build from the OpenHarmony SDK's compiler; set `ohos: true` if yours sits elsewhere, which also gives the app's Linux desktop build the HarmonyOS library.
- **Tizen**: [flutter-tizen](https://github.com/flutter-tizen/flutter-tizen). An arm build is for the TVs; the x64 build for the TV emulator needs the user define `tizen: true`, which also gives the app's Linux desktop build the Tizen library. A 32-bit arm Linux build gets the Tizen library by default, so a tool for a Linux other than Tizen there sets `tizen: false`.
- **tvOS**: [flutter-tvos](https://fluttertv.dev) on Flutter 3.50 or later, which runs build hooks only after `flutter config --enable-dart-data-assets`. The hook bundles the Apple TV slice; set `tvos_simulator: true` for the simulator.

```yaml
hooks:
  user_defines:
    dart_smb2:
      tizen: true
```

### Read a share

```dart
import 'package:dart_smb2/dart_smb2.dart';

Future<void> main() async {
  final pool = await Smb2Pool.connect(
    host: '192.168.1.10',
    share: 'Music',
    user: 'alice',
    password: 'secret',
  );
  try {
    // List the share's root.
    for (final entry in await pool.listDirectory('')) {
      print('${entry.name}  ${entry.isDirectory ? 'dir' : '${entry.size} B'}');
    }

    // Read a small file whole.
    final cover = await pool.readFile('Album/cover.jpg');
    print('cover: ${cover.length} bytes');

    // Download a large one to disk.
    final bytes = await pool.downloadToFile(
      'Album/01 - Intro.flac',
      '/tmp/intro.flac',
      onProgress: (received, total) => print('$received / $total'),
    );
    print('downloaded $bytes bytes');
  } on Smb2Exception catch (e) {
    print('SMB error: ${e.type.name}: ${e.message}');
  } finally {
    await pool.disconnect();
  }
}
```

### How it works

`Smb2Pool` is the entry point. It runs a few worker isolates, each with its own connection to the share and its own `Smb2Client`, the synchronous client over libsmb2. Your code calls the pool from the isolate that connected it, the UI one too. Each call goes to the least busy worker, and its result comes back without blocking the caller.

<img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/diagrams/architecture.png" width="100%" alt="Architecture: your code calls Smb2Pool, which sends each call to the least busy of its worker isolates (one of them is kept for the short calls); each worker runs an Smb2Client with its own connection to the SMB server, and a watch runs in an isolate of its own">

---

## Working with the pool

### Connecting

```dart
final pool = await Smb2Pool.connect(
  host: 'nas.local',
  share: 'Private',
  user: 'alice',
  password: 'secret',
  seal: true, // require SMB3 encryption
);
```

Paths are relative to the share, and `''` is its root. See [Connection](https://pub.dev/documentation/dart_smb2/latest/topics/Connection-topic.html) for the options, listing the shares of a server and disconnecting.

### Files and directories

```dart
final entries = await pool.listDirectory('Album');
final stat = await pool.stat('Album/01 - Intro.flac');
await pool.mkdir('Backup/2026/11', recursive: true);
await pool.rename('Backup/log.new', 'Backup/log.bin', overwrite: true);
await pool.copyTree('Album', 'Backup/Album');
pool.watch('Inbox').listen((e) => print('${e.action.name} ${e.path}'));
```

A listing carries each entry's metadata, so no request per entry is needed. See [Files and directories](https://pub.dev/documentation/dart_smb2/latest/topics/Files%20and%20directories-topic.html) for metadata, share space, links, copies, watches and the other operations.

### Reading, writing and streaming

```dart
final header = await pool.readFileRange('Album/01 - Intro.flac', length: 64 * 1024);
await pool.writeFile('Notes/todo.txt', utf8.encode('buy milk\n'));
await for (final chunk in pool.streamFile('Album/01 - Intro.flac')) {
  print('${chunk.length} bytes');
}
```

See [Reading and writing](https://pub.dev/documentation/dart_smb2/latest/topics/Reading%20and%20writing-topic.html) for handles, `withFile`, downloads to disk and streamed writes.

### Cancellation and errors

```dart
final token = Smb2CancelToken();
try {
  await pool.downloadToFile('Album/01 - Intro.flac', '/tmp/intro.flac', cancelToken: token);
} on Smb2Exception catch (e) {
  if (e.isAuthError) print('ask for the password again');
  if (e.isTransient) print('try again later');
}
```

A dropped connection is reconnected once for every caller, and the call repeated when that is safe. See [Errors and cancellation](https://pub.dev/documentation/dart_smb2/latest/topics/Errors%20and%20cancellation-topic.html) for every error type and what the pool repeats.

### Your own isolates

`Smb2Client` is the blocking client the workers run. See [Synchronous client](https://pub.dev/documentation/dart_smb2/latest/topics/Synchronous%20client-topic.html) to use it from an isolate of your own.

---

## Permissions

### Android

Add this permission to your app's manifest:

```xml
<uses-permission android:name="android.permission.INTERNET" />
```

### HarmonyOS

Add the permission to `ohos/entry/src/main/module.json5`:

```json5
"requestPermissions": [
  { "name": "ohos.permission.INTERNET" }
]
```

### Tizen

Add the privilege to `tizen/tizen-manifest.xml`:

```xml
<privileges>
  <privilege>http://tizen.org/privilege/internet</privilege>
</privileges>
```

### iOS and tvOS

From iOS and tvOS 14, the system asks the user before the app reaches a server on the local network. Add the reason it shows to `ios/Runner/Info.plist`, or `tvos/Runner/Info.plist`:

```xml
<key>NSLocalNetworkUsageDescription</key>
<string>Reads the files on your network shares.</string>
```

### macOS

Add to `DebugProfile.entitlements` and `Release.entitlements`:

```xml
<key>com.apple.security.network.client</key>
<true/>
```

---

## Documentation

- [API reference](https://pub.dev/documentation/dart_smb2/latest/), with these guides:
  - [Connection](https://pub.dev/documentation/dart_smb2/latest/topics/Connection-topic.html): connecting a pool, its options, listing shares, paths and disconnecting
  - [Files and directories](https://pub.dev/documentation/dart_smb2/latest/topics/Files%20and%20directories-topic.html): listings, metadata, share space, managing files and trees, links, copies and watching a directory
  - [Reading and writing](https://pub.dev/documentation/dart_smb2/latest/topics/Reading%20and%20writing-topic.html): ranges, handles, streaming, downloads, uploads and writes
  - [Errors and cancellation](https://pub.dev/documentation/dart_smb2/latest/topics/Errors%20and%20cancellation-topic.html): cancel tokens, error types and reconnects
  - [Synchronous client](https://pub.dev/documentation/dart_smb2/latest/topics/Synchronous%20client-topic.html): `Smb2Client` in an isolate of your own
- [Example](example/)
- [CHANGELOG](CHANGELOG.md) and [MIGRATION](MIGRATION.md)

## Licenses

The package is BSD-3-Clause. The [libsmb2](https://github.com/sahlberg/libsmb2) it bundles, by Ronnie Sahlberg, is LGPL-2.1, with [OpenSSL](https://www.openssl.org)'s libcrypto (Apache-2.0) linked in. [NOTICE](NOTICE) has what an app that bundles them should include.

## Project background

I wrote the bindings, the client, the pool and the build hook with Claude Code.

Samba is a trademark of the Software Freedom Conservancy, and Windows a trademark of Microsoft. dart_smb2 is not affiliated with either.

---

*Developed by Alessandro Di Ronza*
