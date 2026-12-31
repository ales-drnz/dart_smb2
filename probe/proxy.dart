// 127.0.0.1:1445 to :445 for Windows, which has no netem: each request is 20 ms late,
// and with an argument the replies of all the connections share a link of that many Mbit/s.
import 'dart:async';
import 'dart:ffi';
import 'dart:io';

Future<void> main(List<String> a) async {
  if (Platform.isWindows) DynamicLibrary.open('winmm.dll').lookupFunction<Uint32 Function(Uint32), int Function(int)>('timeBeginPeriod')(1);
  final rate = a.isEmpty ? 0.0 : double.parse(a.first); // bits per microsecond
  final clock = Stopwatch()..start();
  var free = 0.0; // when the link has sent what it was given, in microseconds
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

    void give(Socket to, List<int> d) {
      try {
        to.add(d);
      } catch (_) {}
    }

    c.listen((d) => Timer(const Duration(milliseconds: 20), () => give(u, d)), onDone: end, onError: (_) => end());
    // A piece at a time, so that the connections take turns on the link.
    var last = 0.0;
    u.listen((d) {
      if (rate == 0) return give(c, d);
      for (var i = 0; i < d.length; i += 16384) {
        final p = d.sublist(i, i + 16384 > d.length ? d.length : i + 16384);
        final now = clock.elapsedMicroseconds.toDouble();
        free = (free > now ? free : now) + p.length * 8 / rate;
        // Timers go by the millisecond and in order: the same wait for all, rounded down.
        last = free > last ? free : last;
        Timer(Duration(milliseconds: (last - now) ~/ 1000), () => give(c, p));
      }
    }, onDone: end, onError: (_) => end());
  });
}
