Everything starts with `Smb2Pool`. You connect it to a share, keep it for as long as your app needs the share, and call it from anywhere in your app except from another isolate. This page covers connecting and disconnecting, then the settings that some apps need.

## Connecting to a share

```dart
final pool = await Smb2Pool.connect(
  host: 'nas.local',
  share: 'Music',
  user: 'alice',
  password: 'secret',
);

final albums = await pool.listDirectory('Albums');
```

One pool is enough for a share. It opens several connections and gives each call to a free one, so you can stream a track, list a folder and download a cover at the same time. The work happens away from your UI, and you do not need a queue or a lock of your own.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/pool_architecture.svg" width="100%" alt="Your app calls Smb2Pool, which gives each call to the least busy of five worker isolates, here worker 4. Each has a queue, an Smb2Client and a TCP connection to port 445 of the share. Worker 1 takes short calls only, a watch has its own isolate. Answers come back in native buffers."></picture>

The host is a name or an address. If the server listens on another port than 445, add it: `nas.local:1445`. An IPv6 address with a port goes in brackets: `[fd00::10]:1445`.

`connect` returns as soon as the first connection is up, and the others join it a moment later. A wrong password therefore counts as one failed login on the server.

When the pool cannot connect, the exception says why:

```dart
try {
  pool = await Smb2Pool.connect(host: host, share: share, user: user, password: password);
} on Smb2Exception catch (e) {
  if (e.isAuthError) {
    showError('Wrong user name or password');
  } else if (e.isNotFound) {
    showError('There is no share called $share');
  } else if (e.isNetworkFailure) {
    showError('$host does not answer');
  } else {
    showError(e.message);
  }
}
```

Some NAS devices answer a wrong user name with `accessDenied` instead. If you connect with a password, treat `e.type == Smb2ErrorType.accessDenied` in the same way. With `seal: true` or `signing: true` it can also mean that the server cannot encrypt or sign, and `e.message` says so.

Once connected, a pool takes care of its connections. If one drops, the pool opens it again and goes on. [Errors and cancellation](https://pub.dev/documentation/dart_smb2/latest/topics/Errors%20and%20cancellation-topic.html) explains what your calls see when that happens.

### The local network on Android

From Android 17, an app that targets SDK 37 or later needs the user's permission to reach devices on the local network. Declare it in the manifest, and request it before you connect:

```xml
<uses-permission android:name="android.permission.ACCESS_LOCAL_NETWORK" />
```

Without the permission the server seems not to answer, and `connect` usually ends with a `timeout`. An app that targets an earlier SDK needs only `INTERNET`.

### Paths

Paths start from the share, so there is no leading slash: `''` is the share itself and `Albums/Night Ferry/01.flac` a file in it. Paths written the Windows way, with backslashes, work too.

### Disconnecting

```dart
await pool.disconnect();
```

Requests already on their way are allowed to finish, for up to five seconds. After that the pool cannot be used again. Connect a new one if you need the share later.

## Finding the shares of a server

If the user only knows the address of the server, you can show them its shares. This does not need a pool:

```dart
final shares = await Smb2Pool.listSharesOn(
  host: 'nas.local',
  user: 'alice',
  password: 'secret',
);

for (final share in shares.where((s) => s.isDisk && !s.isHidden)) {
  print(share.name);
}
```

The filter leaves out printers and the hidden shares that Windows creates for itself.

## Shares without a password

Leave out `user` and `password` to connect to a share that is open to guests:

```dart
final pool = await Smb2Pool.connect(host: 'nas.local', share: 'Public');
```

This works with most NAS devices. A PC with Windows 11 24H2 or Windows Server 2025 no longer accepts guests by default, so there you need an account of that PC. For a Microsoft account, use its email address and password.

## Encryption

Signing stops others on the network from changing your data. Encryption also stops them from reading it. By default the server decides whether to use either, so on a network you do not control, ask for it yourself:

```dart
final pool = await Smb2Pool.connect(
  host: 'nas.local',
  share: 'Private',
  user: 'alice',
  password: 'secret',
  seal: true,
);
```

`seal: true` encrypts everything and needs a server with SMB 3 that has not turned encryption off. For an older server, use `signing: true`. If the server cannot do what you ask, `connect` fails with `accessDenied` instead of going on without protection.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/secure.svg" width="100%" alt="By default the server decides; signing: true signs your data, seal: true encrypts it. SMB 2.0.2 and 2.1 sign with HMAC-SHA256 and cannot encrypt; 3.0 and 3.0.2 use AES-CMAC and AES-128-CCM; 3.1.1 uses AES-GMAC when offered, and offers AES-128-GCM, AES-256-GCM, AES-128-CCM."></picture>

## Coming back from the background

Phones close connections while they sleep, often without telling the app. The pool notices by itself: before it uses a connection that has been idle for a minute, it checks that the server still answers. The first call after a long pause can therefore take a few seconds.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/idle.svg" width="100%" alt="First call on a dead line: with idleCheck, 1 minute by default, an echo gives up after 5 seconds and the pool reconnects; with Duration.zero the call waits for the timeout, 30 seconds. The timer looks every 30 seconds: a line last used at 10 seconds gets its echo at 90."></picture>

In a Flutter app you can hide that delay. Check the connections when the app comes back, before the user taps anything:

```dart
final listener = AppLifecycleListener(
  onHide: pool.pauseChecks,
  onShow: () => pool.checkConnections().ignore(),
);
```

`pauseChecks` saves battery, because it stops the regular checks while nobody is looking, those of your watches included. It also frees the memory that finished transfers had kept for the next ones. `checkConnections` wakes them all, and a watch that had lost its connection tries again at once. It also helps a read that was left on a dead connection when the phone went to sleep: the read goes on within about ten seconds, or a little more if you had checked during the same read before. Dispose the listener when you disconnect the pool.

## Tuning the pool

The defaults suit most apps. A pool has five workers, and each worker is one connection. Four of them carry transfers, and one is kept free for short calls, so a folder opens at once even while files are downloading.

<picture><img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/figures/pool.svg" width="100%" alt="Fourteen short calls, such as stat and listDirectory, go to worker 1 or to a worker in no transfer. Twelve longer ones, such as readFile and copy, go to workers 2 to 5. No arguments give 5 workers, 1 of them interactive; workers: 6 gives 6 and none; pipelined: true gives 5 and none."></picture>

These are the settings worth knowing, with the reason to change each one:

| Setting | Default | Change it when |
| :--- | :--- | :--- |
| `workers` | 5 | The server allows few connections, or you only do one thing at a time |
| `interactiveWorkers` | 1 | You set `workers` yourself and still want quick listings during transfers |
| `timeout` | 30 s | Your requests should fail sooner, or your server is slow to answer. A slow link needs no more: an answer that is still arriving is waited for |
| `connectTimeout` | same as `timeout` | You want to know quickly that a server is off |
| `resumeWithin` | 30 s | Your downloads and streams should wait longer for the network, or fail at once with `Duration.zero` |

If the server allows fewer connections than `workers`, the pool works with those it has. When you set `workers`, no connection is kept free for short calls unless you ask for that too:

```dart
final pool = await Smb2Pool.connect(
  host: 'nas.local',
  share: 'Music',
  user: 'alice',
  password: 'secret',
  workers: 3,
  interactiveWorkers: 1,
  connectTimeout: const Duration(seconds: 5),
);
```

There is also `pipelined`, a mode in which each connection carries several requests at once. It is tested against Samba: every test in which the mode can make a difference runs with it as well. The [connect](https://pub.dev/documentation/dart_smb2/latest/dart_smb2/Smb2Pool/connect.html) reference describes it, together with the remaining options.
