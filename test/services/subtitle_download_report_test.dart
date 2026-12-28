import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/exceptions/media_server_exceptions.dart';
import 'package:plezy/media/media_source_info.dart';
import 'package:plezy/models/plex/plex_subtitle_search_result.dart';
import 'package:plezy/services/subtitle_download_report.dart';

void main() {
  PlexSubtitleSearchResult result(String key) => PlexSubtitleSearchResult(
    id: 1,
    key: key,
    codec: 'srt',
    languageCode: 'deu',
    providerTitle: 'OpenSubtitles',
    title: 'Der Geheime Film',
    displayTitle: 'Der Geheime Film (Deutsch)',
    score: 660,
    perfectMatch: true,
  );
  MediaSubtitleTrack row(int id) => MediaSubtitleTrack(
    id: id,
    codec: 'srt',
    languageCode: 'deu',
    title: 'Der Geheime Film',
    selected: false,
    forced: false,
    key: '/library/streams/$id',
  );

  test('tells how it went, without titles and addresses', () {
    final report = SubtitleDownloadReport(languageCode: 'de', picked: false)
      ..version(1, 2)
      ..searched([result('/library/streams/7'), result('/library/streams/8')], [result('/library/streams/7')])
      ..asks(result('/library/streams/7'))
      ..accepted()
      ..listed([row(3)], {3})
      ..listed([row(3)], {3})
      ..listed([row(3), row(4)], {3})
      ..failed(
        MediaServerHttpException(
          type: MediaServerHttpErrorType.unknown,
          statusCode: 500,
          message: 'Der Geheime Film',
          requestUri: Uri.parse('https://plex.example.com/library?X-Plex-Token=geheim'),
        ),
      )
      ..ended('applied');

    final lines = [for (final line in report.text.split('\n')) line.replaceFirst(RegExp(r'^\d+ ms: '), '')];
    expect(lines, [
      'Untertitel laden: de, bester Treffer',
      'Version 2 von 2',
      '2 Treffer, erster gleich wie im Menü, andere nicht',
      'Auftrag: OpenSubtitles, srt, deu, Bewertung 660, passt genau',
      'Server nimmt an',
      '1 gelistet, Dateien: deu srt',
      '2 gelistet, Dateien: deu srt, deu srt neu',
      'Fehler: unknown 500',
      'Ergebnis: applied',
    ]);
  });
}
