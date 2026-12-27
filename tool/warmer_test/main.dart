import 'dart:async';
import 'dart:io';
import 'package:http/io_client.dart';
import '../lib/services/media_file_warmer.dart';

final ranges = <(int, int)>[];
bool ignoreRange = false;
int slowMs = 0;

Future<HttpServer> serve(String dir) async {
  final server = await HttpServer.bind('127.0.0.1', 0);
  server.listen((r) async {
    try {
      final f = File('$dir${r.uri.path}');
      final size = f.lengthSync();
      final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(r.headers.value('range') ?? '');
      if (ignoreRange || m == null) {
        r.response.contentLength = size;
        await r.response.addStream(f.openRead());
      } else {
        final a = int.parse(m[1]!), b = int.parse(m[2]!) >= size ? size - 1 : int.parse(m[2]!);
        ranges.add((a, b));
        if (slowMs > 0) await Future<void>.delayed(Duration(milliseconds: slowMs));
        r.response.statusCode = 206;
        r.response.headers.set('content-range', 'bytes $a-$b/$size');
        r.response.contentLength = b - a + 1;
        await r.response.addStream(f.openRead(a, b + 1));
      }
      await r.response.close();
    } catch (_) {}
  });
  return server;
}

Future<void> main(List<String> args) async {
  final dir = args[0];
  final server = await serve(dir);
  Uri u(String f) => Uri.parse('http://127.0.0.1:${server.port}/$f');
  for (final f in args.skip(1)) {
    final size = File('$dir/$f').lengthSync();
    for (final sec in [0, 61, 118]) {
      ranges.clear();
      final w = MediaFileWarmer(client: IOClient(), uri: u(f));
      final clock = Stopwatch()..start();
      await w.run(position: Duration(seconds: sec));
      var check = '';
      if (sec > 0) {
        final p = Process.runSync('ffprobe', ['-v', 'error', '-select_streams', 'v:0', '-show_entries', 'packet=pts_time,pos,flags', '-of', 'csv=p=0', '$dir/$f']);
        int? pos;
        for (final l in (p.stdout as String).trim().split('\n')) {
          final c = l.split(',');
          if (c.length > 2 && c[2].contains('K') && double.parse(c[0]) <= sec) pos = int.tryParse(c[1]);
        }
        final start = w.resumeRange?.start;
        check = 'keyframe at $pos, diff ${pos == null || start == null ? '-' : pos - start}';
      }
      print('$f size=$size at ${sec}s: read ${w.bytesRead} in ${clock.elapsedMilliseconds}ms, resume=${w.resumeRange} $check');
      print('   $ranges');
    }
  }
  // not a video, empty file, tiny file
  for (final f in ['junk.bin', 'tiny.bin']) {
    ranges.clear();
    final w = MediaFileWarmer(client: IOClient(), uri: u(f));
    await w.run(position: const Duration(seconds: 30));
    print('$f read ${w.bytesRead} resume=${w.resumeRange} $ranges');
  }
  ignoreRange = true;
  final w = MediaFileWarmer(client: IOClient(), uri: u(args[1]));
  try { await w.run(); print('200: NOT refused'); } catch (e) { print('200: $e, read ${w.bytesRead}'); }
  ignoreRange = false; slowMs = 400; ranges.clear();
  final c = MediaFileWarmer(client: IOClient(), uri: u(args[1]));
  final clock = Stopwatch()..start();
  Timer(const Duration(milliseconds: 500), c.cancel);
  try { await c.run(position: const Duration(seconds: 61)); print('cancel: returned'); } catch (e) { print('cancel: ${e.runtimeType}'); }
  print('cancelled after ${clock.elapsedMilliseconds}ms, requests ${ranges.length}');
  for (final h in ['10-1-1-3.abc.plex.direct', '84-1-2-3.abc.plex.direct', 'fd00-0-0-0-0-0-0-1.abc.plex.direct', '10.1.1.3', '172.20.0.5', '172.32.0.5', '192.168.2.2', '8.8.8.8', '100.70.1.1', 'plex', 'plex.example.com', 'nas.fritz.box', '[fe80::1]', '2001:db8::1']) {
    print('$h -> ${isHomeNetworkHost(h)}');
  }
  exit(0);
}
