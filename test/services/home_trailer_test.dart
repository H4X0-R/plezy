import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/services/home_trailer.dart';
import 'package:plezy/services/start_cache_worker.dart';

/// Custom fork: trailers on a TV that is kept off the internet.
void main() {
  setUp(HomeTrailer.resetForTesting);

  final source = Uri.parse(
    'https://10-1-1-3.abc.plex.direct:32400/services/iva/assets/7/video.mp4?X-Plex-Token=secret',
  );
  const place = 'https://video.internetvideoarchive.net/video.mp4?publishedid=7&e=1';

  test('only the address of the provider goes to the home server', () async {
    final asked = <http.BaseRequest>[];
    final client = MockClient.streaming((request, _) async {
      asked.add(request);
      return http.StreamedResponse(const Stream.empty(), 302, headers: {'location': place}, isRedirect: true);
    });
    final address = (await HomeTrailer.addressFor(source, headers: {'X-Plex-Token': 'secret'}, client: client))!;
    expect(address.host, '10.1.1.3');
    expect(address.pathSegments.take(2), ['trailer', 'iva']);
    expect(utf8.decode(base64Url.decode(base64Url.normalize(address.pathSegments.last))), place);
    expect(address.toString(), isNot(contains('secret')));
    expect(asked.single.followRedirects, isFalse);

    // Known for a while, so reading ahead and playing mean the same file.
    expect(await HomeTrailer.addressFor(source, client: client), address);
    expect(asked, hasLength(1));
  });

  test('no address where Plex does not send us to the provider', () async {
    Future<Uri?> answered(int status, [String? location]) => HomeTrailer.addressFor(
      source,
      client: MockClient((_) async => http.Response('', status, headers: {'location': ?location})),
    );
    expect(await answered(200), isNull);
    expect(await answered(404), isNull);
    expect(await answered(302, '/library/parts/1'), isNull);
    expect(await answered(302, 'https://example.com/video.mp4'), isNull);
    expect(await answered(302, 'https://internetvideoarchive.net.example.com/a'), isNull);
    expect(await answered(302, 'http://video.internetvideoarchive.net/a'), isNull);
    expect(
      await HomeTrailer.addressFor(source, client: MockClient((_) async => throw const SocketException('gone'))),
      isNull,
    );
    expect(await answered(302, place), isNotNull, reason: 'a failure is not kept');
  });

  test('two trailers are two files to the cache', () {
    final one = HomeTrailer.throughHome(Uri.parse(place))!;
    final two = HomeTrailer.throughHome(Uri.parse(place.replaceFirst('=7', '=8')))!;
    expect(StartCacheWorker.keyOf(one), isNot(StartCacheWorker.keyOf(two)));
  });

  test('films and other devices stay as they are', () {
    expect(HomeTrailer.isTrailer(source), isTrue);
    expect(HomeTrailer.isTrailer(Uri.parse('https://x/library/parts/1/2/file.mkv')), isFalse);
    expect(HomeTrailer.isNeededFor(source), isFalse, reason: 'not a TV');
  });
}
