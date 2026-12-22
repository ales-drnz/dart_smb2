Connect a pool to a share, list the shares of a server and disconnect.

`Smb2Pool` is the entry point. It runs a few worker isolates, each with its own connection to the share and its own `Smb2Client`, the synchronous client over libsmb2. Your code calls the pool from the isolate that connected it, the UI one too. Each call goes to the least busy worker, and its result comes back without blocking the caller.

<img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/diagrams/architecture.png" width="100%" alt="Architecture: your code calls Smb2Pool, which sends each call to the least busy of its worker isolates (one of them is kept for the short calls); each worker runs an Smb2Client with its own connection to the SMB server, and a watch runs in an isolate of its own">

## Connecting a pool

```dart
final pool = await Smb2Pool.connect(
  host: 'nas.local',
  share: 'Music',
  user: 'alice',
  password: 'secret',
);
```

The workers connect in parallel. When one of them cannot, the others are closed and `connect` throws that worker's `Smb2Exception`: `auth` for wrong credentials, `notFound` for a share that does not exist, a network failure for a host that does not answer. A server that takes fewer connections than the pool has workers refuses it as a whole: give it fewer `workers`.

<img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/diagrams/pool_lifecycle.png" width="100%" alt="Pool lifecycle: connect starts the workers in parallel and throws when one fails, closing the others; calls come from the isolate that connected it, the UI one too; disconnect ends the watches, lets sent requests finish, closes the files and logs off, and kills a worker still busy after 5 seconds">

## Connection options

| Argument | Default | Description |
| :--- | :--- | :--- |
| `user`, `password`, `domain` | none | NTLM credentials. A null password, or no user and an empty password, means an anonymous logon, the one a share for guests takes; `password: ''` with a user logs on to an account without a password |
| `workers` | 5, or 4 when `interactiveWorkers` or `pipelined` is given | Isolates, each with its own connection |
| `interactiveWorkers` | 1 when neither `workers` nor `pipelined` is given, else 0 | How many of the `workers` are kept for the short calls (`stat`, listings, `mkdir`, ...), so they never wait behind a transfer |
| `pipelined` | `false` | Experimental: each worker keeps several reads and writes through handles (streams, downloads and uploads too), and the listings, opens for reading, closes, small whole-file reads, small uploads, stats and echoes, in flight on its connection, and the pool keeps no more bytes on the way than the link needs |
| `timeout` | 30 s | Bounds every request, the connection included |
| `connectTimeout` | `timeout` | Bounds the connections and reconnects instead, so a host that does not answer is given up sooner |
| `idleCheck` | 1 min | A worker idle this long (the device's sleep included) sends an echo that gives up after 5 s, on a timer and before its next call, and reconnects when its line is dead; `Duration.zero` turns it off, and a value under a second is refused |
| `seal` | `false` | Require SMB3 encryption: AES-128-GCM or AES-256-GCM on SMB 3.1.1, AES-128-CCM on 3.0 |
| `signing` | `false` | Require signed messages |
| `version` | `Smb2Version.any` | The dialect to negotiate, from `v202` to `v311` |

```dart
final secure = await Smb2Pool.connect(
  host: 'nas.local',
  share: 'Private',
  user: 'alice',
  password: 'secret',
  seal: true,
  version: Smb2Version.v311,
  timeout: const Duration(seconds: 10),
);
```

## Choosing the settings

The pool is safe to call concurrently, from the isolate that connected it, with as many calls at once as you like: it queues them on its workers, and needs no lock of yours around it. A lock would serialize the calls the workers could serve side by side.

- `workers`: how many calls run at once. The default, four and a fifth for the short calls, suits most apps; 1 or 2 is enough for one stream at a time.
- `interactiveWorkers: 1` keeps one worker for the short calls, so a listing or a `stat` answers while streams or downloads keep the others busy. The short calls use the others too while no transfer runs there. Set it with your own `workers`: `workers: 3` alone keeps none.
- For a small part of a file (the tags, a cover), call `readFileRange`: one request opens, reads and closes, against three with `openFile`, `readFromHandle` and `closeHandle`.
- To play a file, call `streamFile` and seek with `start` and `end`. The open brings the first chunk, or its first part, and the next one is read while the player decodes the current one.

<img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/diagrams/short_calls.png" width="100%" alt="A stat during a stream: with one worker, or every worker busy, it waits for the reads queued before it; with interactiveWorkers: 1 it is answered at once on a worker of its own; on a pipelined worker it is sent between the sub-reads in flight">

With `idleCheck`, the first call after a pause waits a few seconds at most for a line that died meanwhile, instead of its `timeout`. Each idle worker sends a small echo every `idleCheck` or so, a minute by default, and a call after a pause that long waits one round trip more for its check. `Duration.zero` turns it off.

<img src="https://raw.githubusercontent.com/ales-drnz/dart_smb2/main/imgs/diagrams/idle_check.png" width="100%" alt="The first call after a pause on a line that died silently: with idleCheck off it waits its timeout before the reconnect and the retry; with idleCheck an echo gives up within 5 seconds, then the worker reconnects and the call goes through">

An app that knows when it comes back, or when the network changed, need not wait for a call to find out: `checkConnections` checks every idle connection now, reconnects the dead ones and tells whether every worker has a connection. It works with `idleCheck` off too. `pauseChecks` stops the echoes on a timer, and the retries of a worker that could not reconnect, until the next `checkConnections`; calls work meanwhile. In a Flutter app:

```dart
final listener = AppLifecycleListener(
  onHide: pool.pauseChecks,
  onShow: () => pool.checkConnections().ignore(),
);
```

A media player, for example:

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

// Browsing, on the interactive worker, while a track plays.
final albums = await pool.listDirectory('Albums');

// The tags at the head of a FLAC file, in one request.
final head = await pool.readFileRange('Albums/A/01.flac', length: 64 * 1024);

// The track, from the point the user seeks to.
final audio = pool.streamFile('Albums/A/01.flac', start: seekOffset);
```

## Encryption and signing

libsmb2 signs and encrypts through OpenSSL's libcrypto, which the bundled library carries. With `seal: true` on SMB 3.1.1 it offers AES-128-GCM, AES-256-GCM and AES-128-CCM, in that order. Windows and Samba pick by their own order, AES-128-GCM by default; ksmbd takes the client's first. SMB 3.0 and 3.0.2 always use AES-128-CCM. There is no setting for the order. Signing uses AES-GMAC on SMB 3.1.1 when the server offers it, else AES-CMAC on SMB 3, and HMAC-SHA256 on SMB 2.

With the defaults a session is encrypted or signed only when the server requires it. On a network you do not trust, set `seal: true`, or at least `signing: true`: without them, one on the path can change the data, or have the two sides agree on an older version of SMB.

### Windows 11 24H2 and Windows Server 2025

From Windows 11 24H2 and Windows Server 2025 on, a Windows machine that shares folders requires every session to be signed, and its guest account is off:

- libsmb2 signs whenever the server asks for it, so these shares work without `signing: true`; set it to refuse servers that do not sign;
- a signed session needs a real logon: without a user (anonymous) or as guest there is no key to sign with, and the connection fails with `auth` or `accessDenied`. Pass an account of that machine, or a Microsoft account's email and password;
- the same versions also stop Windows itself, as a client, from logging on to other servers as guest ("insecure guest logons"). dart_smb2 still reaches a NAS share that allows guests, with an anonymous logon (no user), unless the NAS requires signing too.

### Guest access

A share that allows guests is reached without a user. A logon with a user and a password that the server turns into a guest one, as Samba's `map to guest = Bad User` does for an unknown user, fails with `accessDenied`, as current Windows refuses it: nothing signs the reply that says guest, so one on the path could forge it and turn signing and encryption off.

## Listing the shares of a server

`listSharesOn` needs no pool: it connects to `IPC$` from a short-lived isolate, lists the shares and disconnects. It takes `seal`, `signing` and `version` as `connect` does.

```dart
final shares = await Smb2Pool.listSharesOn(
  host: 'nas.local',
  user: 'alice',
  password: 'secret',
);
for (final share in shares.where((s) => s.isDisk && !s.isHidden)) {
  print('${share.name}  ${share.remark}');
}
```

## Paths

Paths are relative to the share: `''` is its root, `Album/cover.jpg` a file in it. A leading slash is dropped and backslashes become slashes, so `/Album\cover.jpg` names the same file. A path with a NUL character fails with `invalidParam` before it reaches the server.

## Disconnecting

```dart
await pool.disconnect();
```

Each worker finishes the requests it has already been sent, closes its open files and logs off, and its isolate ends. A worker that does not finish within 5 seconds is killed. A reconnect in progress is aborted, and later calls fail with a `state` error. The watches end first: one whose server stops answering takes up to about 15 seconds (see [Files and directories](https://pub.dev/documentation/dart_smb2/latest/topics/Files%20and%20directories-topic.html)).

When a connection drops while the pool is open, the pool reconnects on its own. See [Errors and cancellation](https://pub.dev/documentation/dart_smb2/latest/topics/Errors%20and%20cancellation-topic.html).
