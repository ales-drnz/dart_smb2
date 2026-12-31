// 127.0.0.1:1445 to :445 for Windows, which has no netem: each request is 20 ms late,
// and with an argument the replies of all the connections share a link of that many Mbit/s,
// and with a second one a queue of that many milliseconds: beyond it nothing more is taken from the server.
import 'dart:async';
import 'dart:collection';
import 'dart:ffi';
import 'dart:io';

void give(Socket to, List<int> d) {
  try {
    to.add(d);
  } catch (_) {}
}

Future<void> main(List<String> a) async {
  if (Platform.isWindows) DynamicLibrary.open('winmm.dll').lookupFunction<Uint32 Function(Uint32), int Function(int)>('timeBeginPeriod')(1);
  final rate = a.isEmpty ? 0.0 : double.parse(a.first); // bits per microsecond
  final deep = a.length < 2 ? double.infinity : double.parse(a[1]) * 1000;
  final full = <StreamSubscription<void>>[];
  final clock = Stopwatch()..start();
  var free = 0.0; // when the link has sent what it was given, in microseconds
  final queue = Queue<(double, Socket, List<int>)>();
  var waiting = false;
  void pump() {
    if (waiting) return;
    while (queue.isNotEmpty) {
      final left = queue.first.$1 - clock.elapsedMicroseconds;
      if (left > 500) {
        waiting = true;
        Timer(Duration(milliseconds: (left / 1000).round()), () {
          waiting = false;
          pump();
        });
        return;
      }
      final (_, to, p) = queue.removeFirst();
      give(to, p);
      if (full.isNotEmpty && free - clock.elapsedMicroseconds < deep) full.removeAt(0).resume();
    }
  }

  final s = await ServerSocket.bind('127.0.0.1', 1445);
  s.listen((c) async {
    final u = await Socket.connect('127.0.0.1', 445);
    c.setOption(SocketOption.tcpNoDelay, true);
    u.setOption(SocketOption.tcpNoDelay, true);
    c.done.ignore();
    u.done.ignore();
    void end() {
      c.destroy();
      u.destroy();
    }

    c.listen((d) => Timer(const Duration(milliseconds: 20), () => give(u, d)), onDone: end, onError: (_) => end());
    // A piece at a time, so that the connections take turns on the link, and always in order.
    late final StreamSubscription<void> from;
    from = u.listen((d) {
      if (rate == 0) return give(c, d);
      for (var i = 0; i < d.length; i += 16384) {
        final now = clock.elapsedMicroseconds.toDouble();
        final p = d.sublist(i, i + 16384 > d.length ? d.length : i + 16384);
        free = (free > now ? free : now) + p.length * 8 / rate;
        queue.add((free, c, p));
      }
      if (free - clock.elapsedMicroseconds > deep) {
        from.pause();
        full.add(from);
      }
      pump();
    }, onDone: end, onError: (_) => end());
  });
}
