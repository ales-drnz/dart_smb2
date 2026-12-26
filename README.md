<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/banner.svg" width="100%" alt="dart_smb2. SMB2 and SMB3 file shares for Dart and Flutter."></picture>

<p>
<a href="https://pub.dev/packages/dart_smb2"><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/badge_pub.svg" width="93" alt="pub 0.8.0"></picture></a>
<a href="https://github.com/ales-drnz/libsmb2-scripts"><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/badge_engine.svg" width="106" alt="libsmb2 r27"></picture></a>
<a href="LICENSE"><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/badge_license.svg" width="120" alt="BSD-3-Clause"></picture></a>
<a href="https://github.com/ales-drnz/dart_smb2"><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/badge_stars.svg" width="64" alt="Star"></picture></a>
<a href="https://discord.gg/g2Qf4Mq9MP"><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/badge_discord.svg" width="86" alt="Discord"></picture></a>
<a href="https://www.patreon.com/cw/ales_drnz"><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/badge_patreon.svg" width="86" alt="Patreon"></picture></a>
<a href="https://www.buymeacoffee.com/ales.drnz"><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/badge_coffee.svg" width="136" alt="Buy Me a Coffee"></picture></a>
</p>

An SMB2 and SMB3 client for Flutter apps, built on libsmb2. It lists, reads, streams and writes files on Samba, Windows and NAS shares without mounting them.

<p><a href="#documentation"><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/link_guides.svg" width="114" alt="Guides"></picture></a><a href="https://pub.dev/documentation/dart_smb2/latest/"><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/link_api.svg" width="160" alt="API reference"></picture></a><a href="https://pub.dev/packages/dart_smb2/changelog"><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/link_changelog.svg" width="140" alt="Changelog"></picture></a></p>

```sh
flutter pub add dart_smb2
```

```dart
final pool = await Smb2Pool.connect(host: '192.168.1.10', share: 'Music');
final entries = await pool.listDirectory('Night Ferry');
```

---

## Features

<table>
<tr>
<td width="50%" valign="top">
<h3><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/icon_1.svg" width="28" align="absmiddle" alt=""></picture> Signing and encryption</h3>
<p><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/feature_1.svg" width="100%" alt="What signing: true and seal: true use for each dialect: 3.1.1 signs with AES-GMAC, or AES-CMAC if the server has no GMAC, and offers AES-128-GCM, AES-256-GCM and AES-128-CCM; 3.0 uses AES-CMAC and AES-128-CCM; SMB 2 signs with HMAC-SHA256 and cannot encrypt"></picture></p>
<p><code>signing: true</code> and <code>seal: true</code> ask for both. If the server cannot provide them, connecting fails with <code>accessDenied</code>.</p>
</td>
<td width="50%" valign="top">
<h3><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/icon_2.svg" width="28" align="absmiddle" alt=""></picture> Listings with metadata</h3>
<p><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/feature_2.svg" width="100%" alt="listDirectory returns the entries with name, size and times. For a small directory it is one compound request: CREATE, two QUERY_DIRECTORY and CLOSE. The entries are an example"></picture></p>
<p><code>listDirectory</code> gives each name with its size, type and times. <code>streamDirectory</code> can walk a whole tree.</p>
</td>
</tr>
<tr></tr>
<tr>
<td width="50%" valign="top">
<h3><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/icon_3.svg" width="28" align="absmiddle" alt=""></picture> Reads by range</h3>
<p><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/feature_3.svg" width="100%" alt="A file of 31.4 MB drawn to scale, with the 256 KiB that are read: under one hundredth. Below, the messages between client and server: readFileRange takes one round trip, openFile, read and close take three"></picture></p>
<p><code>readFileRange</code> reads only the bytes you ask for, such as the tags at the start of a track.</p>
</td>
<td width="50%" valign="top">
<h3><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/icon_4.svg" width="28" align="absmiddle" alt=""></picture> Streams with read-ahead</h3>
<p><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/feature_4.svg" width="100%" alt="streamFile in chunks of 4 MiB, the first of 128 KiB at most: while your listener handles one chunk the next two are read ahead. While it is paused no new read is sent"></picture></p>
<p><code>streamFile</code> keeps two chunks ahead of your listener, and sends no new read while it is paused.</p>
</td>
</tr>
<tr></tr>
<tr>
<td width="50%" valign="top">
<h3><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/icon_5.svg" width="28" align="absmiddle" alt=""></picture> Copies on the server</h3>
<p><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/feature_5.svg" width="100%" alt="copy asks the server to copy: requests of 16 MiB, each 16 chunks of 1 MiB, into a temporary file that takes the final name once complete. If the server refuses, the data goes through your machine. A taken name fails before any data"></picture></p>
<p><code>copy</code> lets the server move the data itself. If it refuses, the data goes through your machine instead.</p>
</td>
<td width="50%" valign="top">
<h3><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/icon_6.svg" width="28" align="absmiddle" alt=""></picture> Directory changes</h3>
<p><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/feature_6.svg" width="100%" alt="watch gives each change with its action and path: added, modified, removed. overflow means some were lost and the directory must be listed again. After a dropped line it waits 1, 2, 4, 8, 16 and then 32 seconds between tries, with no limit"></picture></p>
<p><code>watch</code> gives the changes made by any client, reconnects by itself and says when some may be lost.</p>
</td>
</tr>
</table>

---

## Install

```yaml
dependencies:
  dart_smb2: ^0.8.0
```

Needs Flutter 3.47 or later, or Flutter-OH 3.41.9 or later for HarmonyOS. The first build downloads libsmb2 and checks its SHA-256.

| Platform&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp; | Minimum | Architectures | Size |
| :--- | :--- | :--- | :--- |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_android.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;Android<br><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_androidtv.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;Android&nbsp;TV<br><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_wearos.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;Wear&nbsp;OS | 7.0 (SDK 24) | `arm64-v8a` `armeabi-v7a` `x86_64` | 2.4,&nbsp;1.8,&nbsp;3.3&nbsp;MB |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_apple.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;iOS, tvOS | 13.0 | `arm64` `x86_64` | 1.4,&nbsp;2.3&nbsp;MB |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_apple.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;macOS | 10.15 | `arm64` `x86_64` | 1.4,&nbsp;2.3&nbsp;MB |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_windows.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;Windows | 10 | `arm64` `x86_64` | 1.8,&nbsp;2.9&nbsp;MB |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_linux.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;Linux | glibc 2.31 | `aarch64` `x86_64` | 2.6,&nbsp;3.6&nbsp;MB |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_tizen.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;Tizen | 6.0 | `armv7l`<br>Emulator: `x86_64` | 1.3,&nbsp;3.3&nbsp;MB |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_webos.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;webOS | 26 | `armv7l` | 1.3&nbsp;MB |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_harmonyos.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;HarmonyOS | 5.0 (API 12) | `arm64-v8a` `x86_64` | 2.1,&nbsp;3.0&nbsp;MB |

---

## Quick start

```dart
final pool = await Smb2Pool.connect(
  host: '192.168.1.10',
  share: 'Music',
  user: 'alice',
  password: 'secret',
);

for (final entry in await pool.listDirectory('')) {
  print('${entry.name}  ${entry.size}');
}

await pool.disconnect();
```

Paths are relative to the share, and `''` is its root. A pool serves one share.

---

## Working with the pool

### <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/title_folder.svg" width="28" align="absmiddle" alt=""></picture> Files and directories

```dart
await pool.mkdir('Backup/2026/11', recursive: true);
await pool.rename('Backup/log.new', 'Backup/log.bin', overwrite: true);
await pool.copyTree('Album', 'Backup/Album');
pool.watch('Inbox').listen((e) => print('${e.action.name} ${e.path}'));
```

`copyTree` has the server move the data, and goes through your machine only when the server refuses. See [Files and directories](https://pub.dev/documentation/dart_smb2/latest/topics/Files%20and%20directories-topic.html).

### <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/title_edit_document.svg" width="28" align="absmiddle" alt=""></picture> Reading and writing

```dart
final header = await pool.readFileRange('Album/01.flac', length: 64 * 1024);
await pool.writeFile('Notes/todo.txt', utf8.encode('buy milk\n'));
```

To read one file in several steps, `withFile` keeps it open and closes it on every exit path. See [Reading and writing](https://pub.dev/documentation/dart_smb2/latest/topics/Reading%20and%20writing-topic.html).

### <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/title_waves.svg" width="28" align="absmiddle" alt=""></picture> Streaming

```dart
await for (final chunk in pool.streamFile('Album/01.flac', start: offset)) {
  decoder.add(chunk);
}
```

The next two chunks are already on their way while you handle the current one. See [Reading and writing](https://pub.dev/documentation/dart_smb2/latest/topics/Reading%20and%20writing-topic.html).

### <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/title_swap_vert.svg" width="28" align="absmiddle" alt=""></picture> Downloads and uploads

```dart
await pool.downloadToFile('Album/01.flac', '/tmp/01.flac',
    onProgress: (received, total) => print('$received / $total'));
await pool.uploadFile('/tmp/cover.jpg', 'Album/cover.jpg');
```

The new file takes the place of the old one only once complete, so a reader never sees half of it. See [Reading and writing](https://pub.dev/documentation/dart_smb2/latest/topics/Reading%20and%20writing-topic.html).

### <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/title_lock.svg" width="28" align="absmiddle" alt=""></picture> Signing and encryption

```dart
final pool = await Smb2Pool.connect(
  host: '192.168.1.10',
  share: 'Music',
  user: 'alice',
  password: 'secret',
  seal: true, // SMB3 encryption, or signing: true to sign only
);
```

By default a session is signed or encrypted only when the server requires it, so ask for it on a network you do not trust. Both need a user and a password, because a guest session has no key. See [Connection](https://pub.dev/documentation/dart_smb2/latest/topics/Connection-topic.html).

### <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/title_cancel.svg" width="28" align="absmiddle" alt=""></picture> Errors and cancellation

```dart
final token = Smb2CancelToken();
try {
  await pool.listDirectory('Album', cancelToken: token);
} on Smb2Exception catch (e) {
  if (e.isCancelled) return;
  if (e.isAuthError) return askPassword();
  if (e.isTransient) return tryLater();
  rethrow;
}
```

Every failure has the same `type` on every platform. When a connection drops, the pool connects again and repeats a read or a listing once, while the other workers go on. A download, a stream or a read of an open file also waits for the network, 30 seconds by default. See [Errors and cancellation](https://pub.dev/documentation/dart_smb2/latest/topics/Errors%20and%20cancellation-topic.html).

---

## Platform setup

| Platform&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp;&nbsp; | What the app declares |
| :--- | :--- |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_android.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;Android | `android.permission.INTERNET` in the manifest. An app that targets SDK 37 also asks the user for `android.permission.ACCESS_LOCAL_NETWORK` |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_apple.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;iOS, tvOS | `NSLocalNetworkUsageDescription` in `Info.plist` |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_apple.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;macOS | `com.apple.security.network.client` in both entitlements files |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_harmonyos.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;HarmonyOS | `ohos.permission.INTERNET` in `module.json5`. Builds with [Flutter-OH](https://gitcode.com/CPF-Flutter/flutter_flutter) 3.41.9 or later |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_tizen.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;Tizen | `http://tizen.org/privilege/internet` in `tizen-manifest.xml`. Builds with [flutter-tizen](https://github.com/flutter-tizen/flutter-tizen), and the x64 emulator needs the user define `tizen: true` |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_webos.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;webOS | Nothing. Builds with [flutter-webos](https://github.com/lg-flutter-webos/flutter-webos) 3.47.9 or later, for its default `arm` target |
| <picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/os_apple.svg" width="20" align="absmiddle" alt=""></picture>&nbsp;tvOS | Builds with [flutter-tvos](https://fluttertv.dev) on Flutter 3.50 or later, after `flutter config --enable-dart-data-assets`. The simulator needs `tvos_simulator: true` |

Windows and Linux need nothing. Android TV and Wear OS run your Android build, so they need the same permission.

Each release is tested against a real Samba server. Android, Android TV and Wear OS run in their emulators, and iOS and tvOS in their simulators. The Tizen and webOS apps run on a computer that imitates the TV's processor, with the system libraries of the TV. The webOS app has not been tested on a real LG TV yet.

User defines go under `hooks: user_defines: dart_smb2:` in the app's `pubspec.yaml`.

---

## How it works

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/architecture.svg" width="100%" alt="Your app calls Smb2Pool, which gives each call to the least busy of five worker isolates, here worker 4. Each has a queue, an Smb2Client and a TCP connection to port 445 of the share. Worker 1 takes short calls only, a watch has its own isolate. Answers come back in native buffers."></picture>

---

## Limits

- SMB 2.0.2 to 3.1.1, without SMB1. Sign-in is NTLM, without Kerberos.
- The default pool opens five connections. If the server accepts fewer, the pool works with those it has.
- After a reconnect a file is reopened by its path. If someone replaced it meanwhile, the call fails with `io`. A file that was written over in place counts as the same one, and so can one that was deleted and made again, if the server gives it the id of the old one.
- An upload does not wait for the network to return: it fails, and you start it again.
- No web, where Dart has no `dart:ffi`.

---

## Documentation

The guides:

- [Connection](https://pub.dev/documentation/dart_smb2/latest/topics/Connection-topic.html): connecting a pool, its options, listing shares, paths and disconnecting
- [Files and directories](https://pub.dev/documentation/dart_smb2/latest/topics/Files%20and%20directories-topic.html): listings, metadata, share space, managing files and trees, links, copies and watching a directory
- [Reading and writing](https://pub.dev/documentation/dart_smb2/latest/topics/Reading%20and%20writing-topic.html): ranges, handles, streaming, downloads, uploads and writes
- [Errors and cancellation](https://pub.dev/documentation/dart_smb2/latest/topics/Errors%20and%20cancellation-topic.html): cancel tokens, error types and reconnects
- [Synchronous client](https://pub.dev/documentation/dart_smb2/latest/topics/Synchronous%20client-topic.html): `Smb2Client` in an isolate of your own

And also:

- [API reference](https://pub.dev/documentation/dart_smb2/latest/): every class and method
- [Example](example/)
- [CHANGELOG](CHANGELOG.md) and [MIGRATION](MIGRATION.md)

---

## The ecosystem

The four packages share one style and work on their own. Together they take a track from a server to the speaker.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/ecosystem.svg" width="100%" alt="dart_jellyfin and dart_plex give the URLs of the music on a Jellyfin or Plex server, dart_smb2 the files on a NAS or a PC. mpv_audio_kit plays them on phones, computers, TVs, watches and the web"></picture>

---

## Star history

<a href="https://star-history.com/#ales-drnz/mpv_audio_kit&ales-drnz/dart_smb2&ales-drnz/dart_jellyfin&ales-drnz/dart_plex&Date"><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/stars.svg" width="100%" alt="GitHub stars on 2026-12-25: mpv_audio_kit 50, dart_smb2 10, dart_jellyfin 2, dart_plex 1"></picture></a>

---

## License

BSD-3-Clause. The bundled [libsmb2](https://github.com/sahlberg/libsmb2) ([libsmb2-r27](https://github.com/ales-drnz/dart_smb2/releases/tag/libsmb2-r27)), by Ronnie Sahlberg, is LGPL-2.1, with OpenSSL's libcrypto (Apache-2.0) linked in. [NOTICE](NOTICE) has what your app should include.

Samba is a trademark of the Software Freedom Conservancy, and Windows a trademark of Microsoft. dart_smb2 is not affiliated with either.

If these packages help you, you can support the work on [Patreon](https://www.patreon.com/cw/ales_drnz) or [Buy Me a Coffee](https://www.buymeacoffee.com/ales.drnz).

<p><a href="https://ales-drnz.com"><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/foot_author.svg" width="50%" alt="Alessandro Di Ronza"></picture></a><a href="https://claude.com/claude-code"><picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/foot_claude.svg" width="50%" alt="Made with Claude"></picture></a></p>
