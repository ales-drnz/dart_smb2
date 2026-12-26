The same Dart code runs on every platform, but each system wants its own setup. This page covers what to add to your app before you ship it, and then what has been tested on TVs, watches and HarmonyOS.

## Before the first build

The package needs Flutter 3.38.1 or later, or Flutter-OH 3.41.9 or later for HarmonyOS.

The connection comes from libsmb2, a native library. You do not install it: the first build for each platform downloads the right file and checks it, so that build needs a network connection. There is no version for 32-bit x86 Android emulators, and a build for one stops with an error.

## Setting up each platform

### Android

Add the permission to `android/app/src/main/AndroidManifest.xml`:

```xml
<uses-permission android:name="android.permission.INTERNET" />
```

Flutter adds it by itself to debug builds. If you forget it, everything works until you try a release build. An app that targets SDK 37 or later also asks the user for access to the local network, as [Connection](https://pub.dev/documentation/dart_smb2/latest/topics/Connection-topic.html) explains.

### iOS

Tell the user why your app looks for a server on the local network. iOS shows this text when it asks for the permission. Add it to `Info.plist`:

```xml
<key>NSLocalNetworkUsageDescription</key>
<string>To open the files on your NAS</string>
```

### macOS

Add this to both `DebugProfile.entitlements` and `Release.entitlements`:

```xml
<key>com.apple.security.network.client</key>
<true/>
```

### Windows and Linux

They need nothing.

### Android TV

An Android app with this package already runs on Android TV, Google TV and Fire TV, with the same permission. The package adds nothing for the remote or the home screen of the TV, so those are up to your app.

### Wear OS

An Android app with this package also runs on Wear OS watches, on its own and without a phone nearby. It needs the same permission. A watch away from its phone often has no connection, so download the files that the user wants to keep at hand.

### tvOS

Flutter does not build for tvOS on its own. Use [flutter-tvos](https://fluttertv.dev) on Flutter 3.50 or later, and turn on the bundling of native libraries once:

```sh
flutter config --enable-dart-data-assets
```

The app needs the same text in `Info.plist` as on iOS. A build for the Apple TV needs no other setup. To build for the simulator, say so in your app's `pubspec.yaml`:

```yaml
hooks:
  user_defines:
    dart_smb2:
      tvos_simulator: true
```

Remove the line before you build for the Apple TV.

### Tizen

The package runs on Samsung TVs with Tizen 6.0 or later, which means models from 2021 on. You build the app with [flutter-tizen](https://github.com/flutter-tizen/flutter-tizen). Add the privilege to `tizen-manifest.xml`:

```xml
<privileges>
    <privilege>http://tizen.org/privilege/internet</privilege>
</privileges>
```

A build for a TV needs no other setup. The TV emulator runs on the same kind of processor as a Linux computer, and the build cannot tell the two apart. Say that you mean Tizen in your app's `pubspec.yaml`:

```yaml
hooks:
  user_defines:
    dart_smb2:
      tizen: true
```

Remove the line before you build the same app for a Linux desktop. Builds for a TV do not need it, but it does no harm there.

### webOS

The package runs on LG TVs with webOS 26 or later. You build the app with [flutter-webos](https://github.com/lg-flutter-webos/flutter-webos), LG's version of Flutter, from 3.47.9 on. The package needs no setup of its own.

TVs run 32-bit apps, which is what flutter-webos builds by default. Do not pass `--target-arch arm64`, because there is no library for it.

### HarmonyOS

The package runs on HarmonyOS 5.0 or later and on OpenHarmony from API 12. You build the app with [Flutter-OH](https://gitcode.com/CPF-Flutter/flutter_flutter), the version of Flutter for these systems, from 3.41.9 on. Add the permission to the `module.json5` of your app:

```json5
{
  "module": {
    "requestPermissions": [
      { "name": "ohos.permission.INTERNET" }
    ]
  }
}
```

The build recognises HarmonyOS by the compiler that Flutter-OH uses. If the app starts but says that it cannot load libsmb2, the build has taken it for Linux. Say what you mean in your app's `pubspec.yaml`:

```yaml
hooks:
  user_defines:
    dart_smb2:
      ohos: true
```

Remove the line before you build the same app for a Linux desktop.

## What has been tested

Each release is tested against a Samba server: an app lists folders, reads, writes and streams files, and cancels a read. On HarmonyOS the library does it without an app.

| Platform | Where it is tested |
| :--- | :--- |
| Android TV | The Android TV emulator with Android 16 |
| Wear OS | The Wear OS emulator with Android 14 |
| tvOS | The Apple TV simulator |
| Tizen | A computer that imitates the TV's processor and uses the system library of Tizen 6.0 |
| webOS | A computer that imitates the TV's processor and uses LG's system libraries, because LG has no emulator for native apps |
| HarmonyOS | An emulator with OpenHarmony 7.0 |

An app built with Flutter-OH has also read and written files on that emulator. None of this covers the permissions of a real TV, so try your app on one before you ship it. The package has not been tested yet on a real LG TV or on a real HarmonyOS device.
