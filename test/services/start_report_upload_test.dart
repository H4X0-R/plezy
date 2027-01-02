import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:plezy/database/app_database.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/start_report_upload.dart';
import 'package:plezy/services/start_times.dart';

import '../test_helpers/backend_client_fixtures.dart';

void main() {
  test('a video on a device gets a name that tells neither', () {
    final key = StartTimes.keyFor('device', '4711')!;
    expect(key, matches(RegExp(r'^[0-9a-f]{16}$')));
    expect(key, isNot(StartTimes.keyFor('device', '4712')));
    expect(key, isNot(StartTimes.keyFor('other', '4711')));
    expect(StartTimes.keyFor(null, '4711'), isNull);
    expect(StartTimes.keyFor('device', ''), isNull);
  });

  group('through Plex', () {
    late AppDatabase database;
    setUp(() => PlexApiCache.initialize(database = AppDatabase.forTesting(NativeDatabase.memory())));
    tearDown(() => database.close());

    final report = StartReport(
      device: 'phone',
      text: [for (var i = 0; i < 400; i++) 'Zeile $i für später: ${i * 7919 % 1009}'].join('\n'),
      key: '0123456789abcdef',
      total: const Duration(milliseconds: 485),
      id: '00c0ffee',
    );

    test('a long report goes in several lines and comes together again', () {
      final lines = report.toLogLines();
      expect(lines.length, greaterThan(1));
      final data = StringBuffer();
      for (final (i, line) in lines.indexed) {
        final match = RegExp('^PLEZY1-00c0ffee-${i + 1}-${lines.length}-([A-Za-z0-9_-]{1,800})\\.\$').firstMatch(line)!;
        data.write(match[1]);
      }
      final packed = base64Url.decode(base64Url.normalize('$data'));
      expect(jsonDecode(utf8.decode(gzip.decode(packed))), {
        'd': 'phone',
        't': report.text,
        'k': '0123456789abcdef',
        'ms': 485,
      });
    });

    test('the owner writes it with their token for the server, whoever watches', () async {
      final requests = <http.Request>[];
      final client = testPlexClient(
        token: 'guest',
        handler: (request) async {
          requests.add(request);
          return http.Response('', 200);
        },
      )..ownerTokenForTesting = () async => 'owner';
      addTearDown(client.close);

      expect(await StartReportUpload.viaPlex(report, client), isTrue);
      final request = requests.single;
      expect((request.method, request.url.path, request.url.query), ('POST', '/log', ''));
      expect(request.headers['X-Plex-Token'], 'owner');
      expect(
        [for (final line in request.body.split('\n')) Uri.splitQueryString(line)],
        [
          for (final line in report.toLogLines()) {'level': '2', 'source': 'Plezy', 'message': line},
        ],
      );
    });

    test("nothing goes to someone else's server", () async {
      var requests = 0;
      final client = testPlexClient(
        handler: (_) async {
          requests++;
          return http.Response('', 200);
        },
      )..ownerTokenForTesting = () async => null;
      addTearDown(client.close);

      expect(await StartReportUpload.viaPlex(report, client), isFalse);
      expect(await StartReportUpload.viaPlex(report, null), isFalse);
      expect(requests, 0);
    });

    test('a refusal or an unknown owner is asked again the next time', () async {
      var status = 401, asked = 0;
      final client = testPlexClient(handler: (_) async => http.Response('', status))
        ..ownerTokenForTesting = () async => ++asked == 1 ? throw const SocketException('offline') : 'owner';
      addTearDown(client.close);

      expect(await StartReportUpload.viaPlex(report, client), isFalse);
      expect(await StartReportUpload.viaPlex(report, client), isFalse);
      status = 200;
      expect(await StartReportUpload.viaPlex(report, client), isTrue);
      expect(asked, 2);
    });
  });
}
