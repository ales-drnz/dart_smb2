// Copyright © 2026 & onwards, Alessandro Di Ronza <ales.drnz@gmail.com>.
// All rights reserved.
// Use of this source code is governed by BSD 3-Clause license that can be found in the LICENSE file.

/// Messages between the [Worker] proxy and the worker
/// isolate (worker_main.dart). Package-private.
///
/// @docImport 'worker.dart';
library;

import 'dart:isolate';
import 'dart:typed_data';

import '../smb2_client.dart' show BatchAnswer;
import '../smb2_error_type.dart';
import '../smb2_exception.dart';
import '../smb2_types.dart';
import 'buffers.dart';
import 'file_identity.dart';

/// What a worker can be asked to do, and the type of its answer, [T].
///
/// One class per request, with its arguments as fields: the worker
/// switches over them all, so a request it does not serve does not compile.
sealed class Request<T> {
  const Request();

  /// Whether the pool's interactive workers serve it: see [Interactive].
  bool get isInteractive => this is Interactive;
}

/// What the pool may do with a request that is on its way.
extension RequestKind on Request<Object?> {
  /// Whether it only reads: it may be cut short and sent again, whatever the
  /// server did with it.
  bool get onlyReads => switch (this) {
    ListDirectory() ||
    ListDirectoryIds() ||
    Stat() ||
    StatVfs() ||
    Readlink() ||
    Echo() ||
    ReadFile() ||
    ReadRange() ||
    Open() ||
    OpenRead() ||
    ReadHandle() ||
    ReadHandleInto() => true,
    CloseHandle(:final wrote) => !wrote,
    _ => false,
  };

  /// The file or directory it opens, which the server may still have open when
  /// the caller has given up; null for none.
  String? get opens => switch (this) {
    ListDirectory(:final path) ||
    ListDirectoryIds(:final path) ||
    ReadFile(:final path) ||
    ReadRange(:final path) ||
    Open(:final path) ||
    OpenRead(:final path) ||
    OpenWrite(:final path) ||
    OpenCopy(source: final path) => path,
    _ => null,
  };
}

/// A request that conflicts with a file still open on the server: it waits
/// for the closes of its [conflicts] that are still in flight.
abstract interface class Mutation {
  /// The paths the request changes.
  List<String> get conflicts;

  /// Whether the request also conflicts with the files below [conflicts]:
  /// the server refuses the rename or the removal of a directory while a
  /// file in it is open.
  bool get coversTree;
}

/// A request whose answer carries the id of a handle the worker opened,
/// which must be closed when nobody waits for the answer any more.
abstract interface class OpensHandle {}

/// A request that comes with a native buffer of [length] bytes to write.
/// The buffer travels beside the request ([Call.buffer]) and still belongs
/// to the pool's isolate.
abstract interface class Write {
  /// Bytes in the buffer.
  int get length;
}

/// A request that comes with a native buffer for the worker to fill
/// ([Call.buffer]). Its answer is the bytes written, which the [Worker]
/// hands back with the buffer as a [FilledChunk].
abstract interface class Fills {
  /// Bytes the buffer holds at most.
  int get length;
}

/// A request whose caller waits for its end even when it cancels: one that
/// waits to be served then is not, and answers [Smb2ErrorType.cancelled]; one
/// under way runs to its end and answers what it did. For the changes that
/// their caller would have to undo, or to look for, if it left first.
abstract interface class Settled {}

/// A test-only fault injection, which the faults themselves do not touch.
abstract interface class Injection {}

/// A request that answers in one round trip or a few, the only kind the
/// pool's interactive workers serve, so that it need not wait behind a
/// transfer
/// (the `interactiveWorkers` of `Smb2Pool.connect`).
abstract interface class Interactive {}

/// Lists a directory.
final class ListDirectory extends Request<List<Smb2DirEntry>>
    implements Interactive {
  /// The directory.
  final String path;

  /// Lists [path].
  const ListDirectory(this.path);
}

/// Lists a directory with the file ids of its `.` and `..`.
final class ListDirectoryIds extends Request<(int, int, List<Smb2DirEntry>)> {
  /// The directory.
  final String path;

  /// Lists [path] with its ids.
  const ListDirectoryIds(this.path);
}

/// Stats a path.
final class Stat extends Request<Smb2Stat> implements Interactive {
  /// The path.
  final String path;

  /// Stats [path].
  const Stat(this.path);
}

/// Space statistics of the share that holds a path.
final class StatVfs extends Request<Smb2StatVfs> implements Interactive {
  /// The path.
  final String path;

  /// The space statistics for [path].
  const StatVfs(this.path);
}

/// Reads the target of a symbolic link.
final class Readlink extends Request<String> implements Interactive {
  /// The link.
  final String path;

  /// Reads the link [path].
  const Readlink(this.path);
}

/// Sends an echo.
final class Echo extends Request<void> implements Interactive {
  /// An echo.
  const Echo();
}

/// How many seconds the echo of a [Probe] waits for its reply: a connection
/// that answers nothing in that time is dead for a call too. Shortened by
/// tests.
int debugProbeSeconds = 5;

/// An echo the pool sends to an idle worker, with a timeout of its own, to
/// find a connection that died without closing before a call does.
final class Probe extends Request<void> {
  /// The echo's timeout in seconds, at most the worker's own timeout.
  final int seconds;

  /// Whether it goes on past [seconds] while the replies before its own are
  /// arriving: for a worker that has calls, whose line may only be slow.
  final bool patient;

  /// A probe that gives up after [seconds].
  const Probe(this.seconds, {this.patient = false});
}

/// Reads a whole file.
final class ReadFile extends Request<Uint8List> {
  /// The file.
  final String path;

  /// Reads [path].
  const ReadFile(this.path);
}

/// Reads a range of a file.
final class ReadRange extends Request<Uint8List> {
  /// The file.
  final String path;

  /// Where the range starts.
  final int offset;

  /// Bytes to read.
  final int length;

  /// Reads [length] bytes of [path] from [offset].
  const ReadRange(this.path, this.offset, this.length);
}

/// Replaces the content of a file with the buffer.
final class WriteFile extends Request<void> implements Write, Mutation {
  /// The file.
  final String path;

  @override
  final int length;

  /// Replaces [path] with [length] bytes.
  const WriteFile(this.path, this.length);

  @override
  List<String> get conflicts => [path];

  @override
  bool get coversTree => false;
}

/// Creates the file [path] with the buffer as its content, in one request;
/// answers whether it did. False, with nothing done, when one request cannot
/// carry it. Fails with [Smb2ErrorType.alreadyExists] when something is
/// there. Nobody opens the file before it is whole, and one that could not be
/// written whole is removed.
final class CreateFile extends Request<bool>
    implements Write, Mutation, Settled {
  /// The file.
  final String path;

  @override
  final int length;

  /// The last-modified time it gets, in microseconds after the Unix epoch;
  /// null leaves it to the server.
  final int? modifiedUs;

  /// Creates [path] with [length] bytes.
  const CreateFile(this.path, this.length, {this.modifiedUs});

  @override
  List<String> get conflicts => [path];

  @override
  bool get coversTree => false;
}

/// What a [Batch] does to each of its paths.
enum BatchKind {
  /// Deletes the file, as [DeleteFile].
  delete,

  /// Removes the empty directory, as [Rmdir].
  rmdir,

  /// Creates the directory, as [Mkdir].
  mkdir,

  /// Copies the file on the server to a temporary one, and renames that
  /// into place.
  copy,
}

/// One change to each of many paths, kept in flight together on the worker's
/// connection; answers the indexes of those it did not make, which the pool
/// makes one by one, each with the errno of its failure, or 0 when nothing
/// tells it, and the bytes of the files it copied. The paths are taken in any
/// order.
///
/// A copy of more than 16 MiB is not made. One that fails leaves no temporary
/// file, unless the connection failed.
final class Batch extends Request<BatchAnswer> implements Mutation, Settled {
  /// The change.
  final BatchKind kind;

  /// The paths changed, or copied.
  final List<String> paths;

  /// The temporary file of each copy; empty for the other kinds.
  final List<String> parts;

  /// Where each copy goes; empty for the other kinds.
  final List<String> targets;

  /// Whether a copy replaces a file that is at its target.
  final bool overwrite;

  /// Makes the change [kind] to [paths].
  const Batch(this.kind, this.paths)
    : parts = const [],
      targets = const [],
      overwrite = false;

  /// Copies each of [paths] to its [targets], through its [parts].
  const Batch.copy(
    this.paths,
    this.parts,
    this.targets, {
    required this.overwrite,
  }) : kind = BatchKind.copy;

  @override
  List<String> get conflicts => kind == BatchKind.copy ? targets : paths;

  @override
  bool get coversTree => kind == BatchKind.rmdir;
}

/// Writes the buffer to a range of a file.
final class WriteRange extends Request<void> implements Write, Mutation {
  /// The file.
  final String path;

  @override
  final int length;

  /// Where the range starts.
  final int offset;

  /// Writes [length] bytes to [path] at [offset].
  const WriteRange(this.path, this.length, this.offset);

  @override
  List<String> get conflicts => [path];

  @override
  bool get coversTree => false;
}

/// Creates a directory.
final class Mkdir extends Request<void> implements Interactive {
  /// The directory.
  final String path;

  /// Creates [path].
  const Mkdir(this.path);
}

/// Removes a directory.
final class Rmdir extends Request<void> implements Mutation, Interactive {
  /// The directory.
  final String path;

  /// Removes [path].
  const Rmdir(this.path);

  @override
  List<String> get conflicts => [path];

  @override
  bool get coversTree => true;
}

/// Deletes a file.
final class DeleteFile extends Request<void> implements Mutation, Interactive {
  /// The file.
  final String path;

  /// Deletes [path].
  const DeleteFile(this.path);

  @override
  List<String> get conflicts => [path];

  @override
  bool get coversTree => false;
}

/// Renames or moves a path.
final class Rename extends Request<void> implements Mutation, Interactive {
  /// The path as it is.
  final String oldPath;

  /// The path it gets.
  final String newPath;

  /// Whether a file at [newPath] is replaced.
  final bool overwrite;

  /// Whether it puts the temporary file of an upload or a copy in its
  /// place: a part of that transfer, which goes to the workers of the
  /// transfers. Many small uploads at once would otherwise all end on the
  /// interactive worker, one after the other.
  final bool endsTransfer;

  /// Renames [oldPath] to [newPath].
  const Rename(
    this.oldPath,
    this.newPath, {
    required this.overwrite,
    this.endsTransfer = false,
  });

  @override
  bool get isInteractive => !endsTransfer;

  @override
  List<String> get conflicts => [oldPath, newPath];

  @override
  bool get coversTree => true;
}

/// Creates a hard link.
final class Link extends Request<void> implements Mutation, Interactive {
  /// The file the link names.
  final String existingPath;

  /// The link.
  final String newPath;

  /// Links [newPath] to [existingPath].
  const Link(this.existingPath, this.newPath);

  @override
  List<String> get conflicts => [newPath];

  @override
  bool get coversTree => false;
}

/// Creates a symbolic link.
final class Symlink extends Request<void> implements Interactive {
  /// What the link points at.
  final String target;

  /// The link.
  final String linkPath;

  /// Whether the target is a directory.
  final bool directory;

  /// Makes [linkPath] point at [target].
  const Symlink(this.target, this.linkPath, {required this.directory});
}

/// Truncates, or extends, a file.
final class Truncate extends Request<void> implements Mutation, Interactive {
  /// The file.
  final String path;

  /// The length it gets.
  final int length;

  /// Sets [path] to [length] bytes.
  const Truncate(this.path, this.length);

  @override
  List<String> get conflicts => [path];

  @override
  bool get coversTree => false;
}

/// Sets the times of a path.
final class SetFileTimes extends Request<void>
    implements Mutation, Interactive {
  /// The path.
  final String path;

  /// The modified time in microseconds since the epoch, or null to leave
  /// it.
  final int? modifiedUs;

  /// The accessed time in microseconds since the epoch, or null to leave
  /// it.
  final int? accessedUs;

  /// Sets the times of [path].
  const SetFileTimes(this.path, {this.modifiedUs, this.accessedUs});

  @override
  List<String> get conflicts => [path];

  @override
  bool get coversTree => false;
}

/// Opens a file for reading.
final class Open extends Request<Opened> implements OpensHandle {
  /// The file.
  final String path;

  /// Whether other clients may delete or rename the file while it is open.
  final bool shareDelete;

  /// Opens [path].
  const Open(this.path, {this.shareDelete = false});
}

/// Opens a file for reading with a range of it, read in the same request
/// as the open when one carries its first part; answers the file and the
/// bytes (fewer only when the file ends first).
final class OpenRead extends Request<(Opened, Uint8List)>
    implements OpensHandle {
  /// The file.
  final String path;

  /// Where the range starts.
  final int offset;

  /// Bytes to read.
  final int length;

  /// Opens [path] with [length] bytes of it from [offset].
  const OpenRead(
    this.path,
    this.offset,
    this.length, {
    this.shareDelete = false,
  });

  /// Whether other clients may delete or rename the file while it is open.
  final bool shareDelete;
}

/// Opens a file for writing.
final class OpenWrite extends Request<Opened> implements OpensHandle, Mutation {
  /// The file.
  final String path;

  /// Whether the file is emptied first.
  final bool truncate;

  /// Whether the file is a temporary one of the pool's, which shares
  /// delete (see `openTemporaryWrite`).
  final bool temporary;

  /// Whether the file is made when it does not exist.
  final bool create;

  /// Opens [path] for writing.
  const OpenWrite(
    this.path, {
    required this.truncate,
    required this.temporary,
    this.create = true,
  });

  @override
  List<String> get conflicts => [path];

  @override
  bool get coversTree => false;
}

/// Reads a range of an open file.
final class ReadHandle extends Request<Uint8List> {
  /// The handle id.
  final int id;

  /// Where the range starts.
  final int offset;

  /// Bytes to read.
  final int length;

  /// Reads [length] bytes of handle [id] from [offset].
  const ReadHandle(this.id, this.offset, this.length);
}

/// Reads a range of an open file into the buffer the request carries.
final class ReadHandleInto extends Request<FilledChunk> implements Fills {
  /// The handle id.
  final int id;

  /// Where the range starts.
  final int offset;

  @override
  final int length;

  /// Reads [length] bytes of handle [id] from [offset] into the buffer.
  const ReadHandleInto(this.id, this.offset, this.length);
}

/// Opens a file for reading and a temporary file for writing, emptied, to
/// copy the first into on the server; answers both.
final class OpenCopy extends Request<(Opened, Opened)>
    implements OpensHandle, Mutation {
  /// The file copied.
  final String source;

  /// The temporary file it is copied to (see `openTemporaryWrite`).
  final String target;

  /// Opens [source] and [target].
  const OpenCopy(this.source, this.target);

  @override
  List<String> get conflicts => [target];

  @override
  bool get coversTree => false;
}

/// Copies a range of one open file to another on the server
/// (FSCTL_SRV_COPYCHUNK_WRITE); answers the bytes copied.
final class CopyChunks extends Request<int> {
  /// The handle id of the source.
  final int source;

  /// The handle id of the target.
  final int target;

  /// Where the range starts, in both files.
  final int offset;

  /// Bytes to copy.
  final int length;

  /// Copies [length] bytes at [offset] of handle [source] to [target].
  const CopyChunks(this.source, this.target, this.offset, this.length);
}

/// Writes the buffer to a range of an open file.
final class WriteHandle extends Request<void> implements Write {
  /// The handle id.
  final int id;

  @override
  final int length;

  /// Where the range starts.
  final int offset;

  /// Whether the calls sent after it on the path of its file see it done,
  /// on a pipelined worker too. Not for the pool's own transfers, whose
  /// caller hears of the file only once they are over.
  final bool ordered;

  /// Writes [length] bytes to handle [id] at [offset].
  const WriteHandle(this.id, this.length, this.offset, {this.ordered = true});
}

/// Flushes an open file to the server's disk.
final class FsyncHandle extends Request<void> {
  /// The handle id.
  final int id;

  /// Flushes handle [id].
  const FsyncHandle(this.id);
}

/// Truncates, or extends, an open file.
final class FtruncateHandle extends Request<void> {
  /// The handle id.
  final int id;

  /// The length it gets.
  final int length;

  /// Sets the file of handle [id] to [length] bytes.
  const FtruncateHandle(this.id, this.length);
}

/// Closes a handle.
final class CloseHandle extends Request<void> {
  /// The handle id.
  final int id;

  /// Whether a server that could not keep the data it had taken fails the
  /// call, rather than nobody hearing of it.
  final bool reports;

  /// Whether the handle may have written: the file changes until the server
  /// has closed it. The close of one that only read may be cut short, as the
  /// server still makes it.
  final bool wrote;

  /// Closes handle [id].
  const CloseHandle(this.id, {this.reports = false, this.wrote = true});
}

/// Closes every handle and logs off, or drops the connection.
final class Close extends Request<void> {
  /// Whether to close the handles and log off, which waits for the server;
  /// otherwise the socket is closed at once, and the server closes the
  /// session's files when it sees that.
  final bool logoff;

  /// The end of the worker.
  const Close({this.logoff = true});
}

/// Stops what a pipelined worker has not sent yet of the call sent as
/// [id], whose caller gave up: the sub-reads of a read, or the whole call
/// while it waits for its turn (behind the other requests in flight, or
/// behind a close or a flush on its handle). Sent without a reply. The
/// call answers [Smb2ErrorType.cancelled] once nothing of it is in flight;
/// a call of one request that is in flight answers with its result.
final class AbortCall extends Request<void> {
  /// The [Call.id] of the call.
  final int id;

  /// Aborts the call sent as [id].
  const AbortCall(this.id);
}

/// Whether a cancellation stops [r] where it is: a sync worker interrupts
/// it. The ones that may take long (transfers, listings, a
/// server-side copy) and those that only read. A change of the share's
/// tree (a rename, a delete, an open for writing, ...) runs to its end,
/// so the next call sees its outcome; so do a close and what opens two
/// handles at once.
bool abortable(Request<Object?> r) => switch (r) {
  ReadHandle() ||
  ReadHandleInto() ||
  WriteHandle() ||
  ReadFile() ||
  ReadRange() ||
  WriteFile() ||
  WriteRange() ||
  CopyChunks() ||
  FsyncHandle() ||
  ListDirectory() ||
  ListDirectoryIds() ||
  Stat() ||
  StatVfs() ||
  Readlink() ||
  Echo() ||
  Open() ||
  OpenRead() => true,
  _ => false,
};

/// Test only: the next [count] sub-reads of a pipelined worker ask libsmb2
/// for half of their bytes, so their replies come back short, as libsmb2's
/// own cut to the credits it holds would make them.
final class InjectShortSubReads extends Request<void> implements Injection {
  /// How many sub-reads are cut.
  final int count;

  /// Cuts the next [count] sub-reads.
  const InjectShortSubReads(this.count);
}

/// Test only: answers the async requests a pipelined worker has in flight
/// (0 for a worker that is not pipelined).
final class InjectInFlight extends Request<int> implements Injection {
  /// Counts the requests in flight.
  const InjectInFlight();
}

/// Test only: answers the read window of a pipelined worker as it stands,
/// and the size of its sub-reads; null for a worker that is not pipelined.
final class InjectWindow extends Request<({int window, int subRead})?>
    implements Injection {
  /// Reads the window.
  const InjectWindow();
}

/// Test only: the next requests fail with a connection error.
final class InjectFailures extends Request<void> implements Injection {
  /// How many requests fail.
  final int count;

  /// Fails the next [count] requests.
  const InjectFailures(this.count);
}

/// Test only: the next request never gets a reply.
final class InjectHang extends Request<void> implements Injection {
  /// Hangs the next request.
  const InjectHang();
}

/// Test only: the next [ReadHandle] returns no bytes.
final class InjectEmptyRead extends Request<void> implements Injection {
  /// Empties the next handle read.
  const InjectEmptyRead();
}

/// Test only: the next handle read returns one byte fewer than asked, as a
/// file cut short after its open would.
final class InjectShortRead extends Request<void> implements Injection {
  /// Shortens the next handle read.
  const InjectShortRead();
}

/// Test only: every [CopyChunks] from now on fails as a server without
/// server-side copy refuses it.
final class InjectRefuseCopy extends Request<void> implements Injection {
  /// Refuses the copies.
  const InjectRefuseCopy();
}

/// Test only: the next change of a path (a rename, a delete, a mkdir, an
/// rmdir, a file created whole or a batch) is done, and its reply lost to a connection failure, as when the
/// connection drops between the two.
final class InjectLoseReply extends Request<void> implements Injection {
  /// Arms it.
  const InjectLoseReply();
}

/// Test only: keeps the worker busy for [milliseconds], as a long call
/// would.
final class InjectBusy extends Request<void> implements Injection {
  /// How long.
  final int milliseconds;

  /// Busy for [milliseconds].
  const InjectBusy(this.milliseconds);
}

/// Test only: answers how many calls the worker skipped, cancelled before
/// they started.
final class InjectSkipped extends Request<int> implements Injection {
  /// Asks for the count.
  const InjectSkipped();
}

/// Test only: answers how many files the worker holds open.
final class InjectHandleCount extends Request<int> implements Injection {
  /// Counts the open handles.
  const InjectHandleCount();
}

/// Test only: how many whole-file calls the worker has made in one request
/// (smb2_read_file or smb2_write_file).
final class InjectFileCompounds extends Request<int> implements Injection {
  /// Counts them.
  const InjectFileCompounds();
}

/// Test only: the worker's isolate exits, as a crash would.
final class InjectExit extends Request<void> implements Injection {
  /// Ends the isolate.
  const InjectExit();
}

/// The connection settings, kept by the pool for every (re)spawn.
final class ConnectParams {
  /// Server host name or IP.
  final String host;

  /// Share to connect to.
  final String share;

  /// User name; empty or null for an anonymous logon.
  final String? user;

  /// Password; null for an anonymous logon, `''` for an account without
  /// one.
  final String? password;

  /// NT domain or workgroup.
  final String? domain;

  /// Timeout of every request.
  final Duration timeout;

  /// Timeout of the connection; null for [timeout].
  final Duration? connectTimeout;

  /// How long a worker stays idle before the pool checks its connection;
  /// zero for never.
  final Duration idleCheck;

  /// How long a read on an open file goes on trying after its connection
  /// was lost; zero for the one repeat of any call.
  final Duration resumeWithin;

  /// Whether to require SMB3 encryption.
  final bool seal;

  /// Whether to require signing.
  final bool signing;

  /// Dialect to negotiate.
  final Smb2Version version;

  /// Whether the workers keep several requests in flight on their
  /// connection (`Smb2Pool.connect`'s `pipelined`).
  final bool pipelined;

  /// The settings of one pool.
  const ConnectParams({
    required this.host,
    required this.share,
    this.user,
    this.password,
    this.domain,
    required this.timeout,
    this.connectTimeout,
    this.idleCheck = Duration.zero,
    this.resumeWithin = Duration.zero,
    this.seal = false,
    this.signing = false,
    this.version = Smb2Version.any,
    this.pipelined = false,
  });
}

/// The worker isolate's argument.
final class Init {
  /// Where the worker sends [Ready] and its replies.
  final SendPort replies;

  /// What to connect to.
  final ConnectParams params;

  /// Test only: the worker exits before connecting.
  final bool exitBeforeConnect;

  /// Test only: the worker never answers.
  final bool neverReady;

  /// The read end of the wake-up channel of a pipelined worker, which the
  /// pool's isolate signals after each request; null when not pipelined.
  final int? wakeFd;

  /// The bytes of reads a pipelined worker keeps in flight at most, fixed;
  /// null for the worker's part of the window of its pool ([board]).
  final int? readWindow;

  /// The read end of the channel that interrupts the calls of a sync
  /// worker: the pool writes to it the id of a call it cancels. Null for a
  /// pipelined worker.
  final int? interruptFd;

  /// The read end of the channel that tells the worker which calls were
  /// cancelled: the pool writes to it the id of each one, and the worker
  /// reads it before each call, to skip one cancelled while it waited.
  /// libsmb2 drops the token of the interrupt of a call that is not the one
  /// in progress, so this one keeps those of the calls still in the queue.
  final int? cancelFd;

  /// The session of the lost connection this worker takes the place of,
  /// which the server closes at the logon; 0 for none.
  final int previousSession;

  /// The address of the `LinkBoard` the pipelined workers of the pool share
  /// (window.dart), 0 for none, and the worker's place on it.
  final int board;

  /// See [board].
  final int line;

  /// The argument of a worker for [params].
  const Init(
    this.replies,
    this.params, {
    this.exitBeforeConnect = false,
    this.neverReady = false,
    this.wakeFd,
    this.readWindow,
    this.interruptFd,
    this.cancelFd,
    this.previousSession = 0,
    this.board = 0,
    this.line = 0,
  });
}

/// The largest sub-read of a pipelined worker.
const int pipelineSubRead = 512 * 1024;

/// The largest window of the pipelined workers: 256 credits of 64 KiB,
/// which leaves room for the compound requests out of the 1024 libsmb2
/// asks for.
const int pipelineMaxWindow = 16 * 1024 * 1024;

/// The requests other than reads a pipelined worker keeps in flight at
/// most: listings, opens, closes, whole-file reads, stats. The next ones
/// wait in turn, in the order they came. Reads are bounded by the read
/// window instead. 32 opendir compounds charge 128 credits, an eighth of
/// what libsmb2 asks for.
const int pipelineMaxOps = 32;

/// The worker's first message once connected.
final class Ready {
  /// Where the pool's isolate sends [Request]s.
  final SendPort commands;

  /// The id of the worker's session on the server.
  final int session;

  /// The connected worker's first message.
  const Ready(this.commands, this.session);
}

/// A request on its way to the worker. [id] 0 asks for no reply.
final class Call {
  /// Matches the reply to the request.
  final int id;

  /// What to do.
  final Request<Object?> request;

  /// The address of the native buffer of a [Write], which the worker reads,
  /// or of a [Fills], which it writes; the pool's isolate frees it.
  final int? buffer;

  /// Whether its caller gave up while a request of it was in flight: a
  /// pipelined worker sends no more of it.
  bool abandoned = false;

  /// The request [id], [request], with its [buffer] if it writes.
  Call(this.id, this.request, [this.buffer]);
}

/// A successful reply.
final class Reply {
  /// The [Call.id] answered.
  final int id;

  /// The result.
  final Object? value;

  /// The result [value] of request [id].
  const Reply(this.id, this.value);
}

/// A failed reply, or (with [id] -1) a failed start.
final class Failure {
  /// The [Call.id] answered, or -1 for the start.
  final int id;

  /// [Smb2Exception.message].
  final String message;

  /// The index of [Smb2Exception.type].
  final int type;

  /// [Smb2Exception.ntStatus].
  final int? ntStatus;

  /// [Smb2Exception.errno].
  final int? errno;

  /// [Smb2Exception.path].
  final String? path;

  /// The failure [e] of request [id].
  Failure(this.id, Smb2Exception e)
    : message = e.message,
      type = e.type.index,
      ntStatus = e.ntStatus,
      errno = e.errno,
      path = e.path;

  /// The exception again, on the receiving side.
  Smb2Exception toException() => Smb2Exception(
    message,
    type: Smb2ErrorType.values[type],
    ntStatus: ntStatus,
    errno: errno,
    path: path,
  );
}

/// Bytes in a `malloc` buffer the worker filled: the receiver owns it.
final class NativeBytes {
  /// The buffer's address; 0 when [length] is 0.
  final int address;

  /// Bytes in the buffer.
  final int length;

  /// [length] bytes at [address].
  const NativeBytes(this.address, this.length);
}

/// [path] as the server compares it: leading slashes dropped, backslashes
/// as slashes, case folded.
String pathKey(String path) => path
    .replaceAll(r'\', '/')
    .replaceAll(_slashes, '/')
    .replaceFirst(_edgeSlashes, '')
    .replaceFirst(_edgeSlashes, '')
    .toLowerCase();

final _slashes = RegExp('/{2,}');

final _edgeSlashes = RegExp(r'^/|/$');
