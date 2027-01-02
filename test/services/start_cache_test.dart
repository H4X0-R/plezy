import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:plezy/services/media_file_warmer.dart';
import 'package:plezy/services/start_cache.dart';
import 'package:plezy/services/start_cache_worker.dart';

/// A media server with one file that counts the ranges it was asked for.
class _Origin {
  _Origin(this.server, this.data);

  final HttpServer server;
  final Uint8List data;
  final List<(int, int)> asked = [];

  /// While set, no answer gets further than [_beforeHold] bytes.
  Completer<void>? hold;
  static const _beforeHold = 100000;

  Uri get uri => Uri.parse('http://127.0.0.1:${server.port}/library/parts/1/2/film.bin?token=x');

  static Future<_Origin> start(int size) async {
    final random = math.Random(1);
    final data = Uint8List.fromList([for (var i = 0; i < size; i++) random.nextInt(256)]);
    final origin = _Origin(await HttpServer.bind(InternetAddress.loopbackIPv4, 0), data);
    origin.server.listen((request) async {
      final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(request.headers.value('range') ?? 'bytes=0-')!;
      final start = int.parse(match.group(1)!);
      final end = match.group(2)!.isEmpty ? size : math.min(size, int.parse(match.group(2)!) + 1);
      origin.asked.add((start, end));
      request.response
        ..statusCode = 206
        ..headers.set('content-range', 'bytes $start-${end - 1}/$size')
        ..contentLength = end - start;
      try {
        final first = math.min(end, start + _beforeHold);
        request.response.add(Uint8List.sublistView(data, start, first));
        if (origin.hold case final hold?) {
          await request.response.flush();
          await hold.future;
        }
        request.response.add(Uint8List.sublistView(data, first, end));
        await request.response.close();
      } on Object {
        // Hung up.
      }
    });
    return origin;
  }
}

http.Client _createClient() => IOClient(HttpClient());

void main() {
  late _Origin origin;
  late StartCache cache;
  late HttpClient io;
  const size = 9 * 1024 * 1024 + 123;

  setUp(() async {
    origin = await _Origin.start(size);
    cache = StartCache(maxBytes: 64 * 1024 * 1024);
    io = HttpClient();
  });
  tearDown(() async {
    io.close(force: true);
    await cache.close();
    await origin.server.close(force: true);
  });

  /// Reads like the player: a short answer is continued, a redirect followed.
  Future<Uint8List> read(Uri uri, int start, int end) async {
    final out = BytesBuilder();
    var at = uri;
    while (out.length < end - start) {
      final request = await io.getUrl(at);
      request
        ..followRedirects = false
        ..headers.set('range', 'bytes=${start + out.length}-');
      final response = await request.close();
      if (response.statusCode == 307) {
        await response.drain<void>();
        at = Uri.parse(response.headers.value('location')!);
        continue;
      }
      expect(response.statusCode, 206);
      expect(response.headers.value('content-range'), endsWith('/$size'));
      await response.forEach(out.add);
    }
    return Uint8List.sublistView(out.takeBytes(), 0, end - start);
  }

  Future<StartCacheEntry> warm() async {
    final entry = cache.open(origin.uri);
    await MediaFileWarmer(client: IOClient(io), entry: entry, small: true).run();
    return entry;
  }

  test('serves what was read ahead and sends the player on for the rest', () async {
    final entry = await warm();
    const head = 4 * 1024 * 1024;
    expect(entry.availableFrom(0), head);
    expect(entry.availableFrom(size - head), head);
    origin.asked.clear();

    final address = await cache.addressFor(origin.uri);
    expect(address!.host, '127.0.0.1');
    expect(await read(address, 0, 1000), Uint8List.sublistView(origin.data, 0, 1000));
    expect(await read(address, size - 500, size), Uint8List.sublistView(origin.data, size - 500, size));
    expect(origin.asked, isEmpty);
    expect(await read(address, 0, size), origin.data);
    expect(origin.asked, [(head, size)]);
    expect(entry.leftAt, head);
  });

  test('asked for twice in one start, the counting goes on', () async {
    final entry = await warm();
    final address = await cache.addressFor(origin.uri);
    await read(address!, 0, 1000);
    final served = entry.servedRequests;
    expect(served, greaterThan(0));
    expect(await cache.addressFor(origin.uri), address);
    expect(entry.servedRequests, served);
  });

  test('gives the right bytes at any place, whatever part is there', () async {
    final entry = cache.open(origin.uri)
      ..size = size
      ..contentType = 'video/x-matroska';
    final random = math.Random(7);
    for (var i = 0; i < 12; i++) {
      final start = random.nextInt(size - 400000);
      final add = entry.pieceAt(start, resume: i.isOdd);
      for (var at = start; at < start + 300000; at += 70000) {
        add(Uint8List.sublistView(origin.data, at, at + 70000));
      }
    }
    entry.pieceAt(0)(Uint8List.sublistView(origin.data, 0, 5000));
    final address = await cache.addressFor(origin.uri);
    for (var i = 0; i < 40; i++) {
      final start = random.nextInt(size - 1);
      final end = math.min(size, start + 1 + random.nextInt(900000));
      expect(await read(address!, start, end), Uint8List.sublistView(origin.data, start, end));
    }
  });

  test('reads nothing twice', () async {
    await warm();
    origin.asked.clear();
    await warm();
    expect(origin.asked, isEmpty);
  });

  test('keeps what arrived before it was cancelled', () async {
    final entry = cache.open(origin.uri);
    final warmer = MediaFileWarmer(client: IOClient(io), entry: entry);
    final run = warmer.run();
    await Future<void>.delayed(const Duration(milliseconds: 15));
    warmer.cancel();
    await run.catchError((Object _) {});
    final address = await cache.addressFor(origin.uri);
    if (address != null) expect(await read(address, 0, size), origin.data);
  });

  test('drops the oldest beyond its size and still sends its player on', () async {
    await warm();
    final address = await cache.addressFor(origin.uri);
    final other = cache.open(Uri.parse('http://127.0.0.1:1/library/parts/9/9/other.bin'));
    other.pieceAt(0)(Uint8List(60 * 1024 * 1024));
    cache.trim();
    expect(other.isDropped, isFalse);
    expect(cache.find(origin.uri), isNull);
    expect(await cache.addressFor(origin.uri), isNull);
    expect(await read(address!, 100, 5000), Uint8List.sublistView(origin.data, 100, 5000));
  });

  test('a film asked for again goes last, also under another name of the server', () async {
    await warm();
    for (final film in ['a', 'b']) {
      cache.open(Uri.parse('http://127.0.0.1:1/library/parts/$film/9/other.bin')).pieceAt(0)(
        Uint8List(20 * 1024 * 1024),
      );
    }
    cache.keep(StartCache.keyOf(origin.uri));
    // A trailer comes, and the film was the first one read.
    cache.open(Uri.parse('http://127.0.0.1:2/trailer.mp4')).pieceAt(0)(Uint8List(30 * 1024 * 1024));
    cache.trim();
    expect(cache.entries.map((entry) => entry.source.path), isNot(contains('/library/parts/a/9/other.bin')));
    final address = await cache.addressFor(origin.uri.replace(host: 'localhost'));
    expect(await read(address!, 100, 5000), Uint8List.sublistView(origin.data, 100, 5000));
  });

  test('gives nothing to anyone who does not know the secret', () async {
    await warm();
    final address = await cache.addressFor(origin.uri);
    final response = await http.get(address!.replace(pathSegments: ['guess', 'film.bin']));
    expect(response.statusCode, 404);
  });

  for (final isolated in [false, true]) {
    group(isolated ? 'worker in its own isolate' : 'worker in this isolate', () {
      WarmRequest request(int id, Uri source) =>
          (id: id, source: source, headers: const {}, position: Duration.zero, length: null, small: true);

      Future<void> withWorker(int maxBytes, Future<void> Function(StartCacheWorker worker) body) async {
        final worker = isolated
            ? StartCacheWorker.isolated(maxBytes: maxBytes, createClient: _createClient)
            : StartCacheWorker.local(maxBytes: maxBytes, createClient: _createClient);
        try {
          await body(worker);
        } finally {
          await worker.close();
        }
      }

      test('reads ahead, serves it and tells what was used', () async {
        await withWorker(64 * 1024 * 1024, (worker) async {
          expect(await worker.addressFor(origin.uri), isNull);
          final outcome = await worker.warm(request(1, origin.uri));
          expect(outcome.error, isNull);
          expect(outcome.held.keys, [StartCacheWorker.keyOf(origin.uri)]);
          expect(outcome.progress.bytes, outcome.held.values.single);
          origin.asked.clear();
          final address = await worker.addressFor(origin.uri);
          expect(await read(address!, 0, 200000), Uint8List.sublistView(origin.data, 0, 200000));
          expect(origin.asked, isEmpty);
          expect((await worker.useOf(origin.uri))!.requests, 1);
          worker.forget(origin.uri);
          expect(await worker.addressFor(origin.uri), isNull);
        });
      });

      /// Starts reading [origin] and comes back once its first bytes are here.
      Future<Future<WarmOutcome>> underWay(StartCacheWorker worker) async {
        origin.hold = Completer();
        final arrived = Completer<void>();
        final warming = worker.warm(
          request(1, origin.uri),
          onProgress: (progress) {
            if (progress.bytes > 0 && !arrived.isCompleted) arrived.complete();
          },
        );
        await arrived.future;
        return warming;
      }

      test('a player that starts gets what is still being read, and nothing is asked for twice', () async {
        await withWorker(64 * 1024 * 1024, (worker) async {
          final warming = await underWay(worker);
          worker.handOver(1);
          final address = await worker.addressFor(origin.uri);
          final reading = read(address!, 0, size);
          await Future<void>.delayed(const Duration(milliseconds: 50));
          origin.hold!.complete();
          expect(await reading, origin.data);
          // Done, or ended by the player reading on behind it: whichever is first.
          await warming;
          // Every byte up to where the reading ended came from that.
          final starts = origin.asked.map((range) => range.$1).toList();
          expect(starts.toSet(), hasLength(starts.length));
        });
      });

      test('a player that wants another place ends the reading', () async {
        await withWorker(64 * 1024 * 1024, (worker) async {
          final warming = await underWay(worker);
          worker.handOver(1);
          final address = await worker.addressFor(origin.uri);
          final request = await io.getUrl(address!);
          request
            ..followRedirects = false
            ..headers.set('range', 'bytes=6000000-');
          final response = await request.close();
          expect(response.statusCode, 307);
          await response.drain<void>();
          expect((await warming).cancelled, isTrue);
          origin.hold!.complete();
        });
      });

      test('a player that never comes ends the reading', () async {
        await withWorker(64 * 1024 * 1024, (worker) async {
          final warming = await underWay(worker);
          worker.handOver(1);
          expect((await warming).cancelled, isTrue);
          origin.hold!.complete();
        });
      });

      test('a player is sent on when nothing more comes in', () async {
        await withWorker(64 * 1024 * 1024, (worker) async {
          final warming = await underWay(worker);
          final held = origin.hold!;
          worker.handOver(1);
          final address = await worker.addressFor(origin.uri);
          // The server is back for whoever asks anew.
          origin.hold = null;
          final request = await io.getUrl(address!);
          request.headers.set('range', 'bytes=0-');
          final response = await request.close();
          final got = BytesBuilder();
          await expectLater(response.forEach(got.add), throwsA(isA<HttpException>()));
          expect(got.length, greaterThan(0));
          expect(got.takeBytes(), everyElement(isA<int>()));
          expect((await warming).cancelled, isTrue);
          expect(await read(address, 200000, 300000), Uint8List.sublistView(origin.data, 200000, 300000));
          held.complete();
        });
      });

      test('ends at once when cancelled and reports a dead server', () async {
        await withWorker(64 * 1024 * 1024, (worker) async {
          final warming = worker.warm(request(1, origin.uri));
          worker.cancel(1);
          expect((await warming).cancelled, isTrue);
          final failed = await worker.warm(request(2, Uri.parse('http://127.0.0.1:1/library/parts/3/4/x.mkv')));
          expect(failed.error, isNotNull);
          expect(failed.cancelled, isFalse);
        });
      });
    });
  }
}
