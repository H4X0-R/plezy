import '../exceptions/media_server_exceptions.dart';
import '../media/media_source_info.dart';
import '../models/plex/plex_subtitle_search_result.dart';
import 'start_report_upload.dart';

/// Custom fork: how fetching a subtitle from the internet went, sent to where
/// the start times go. The server says yes at once and keeps quiet when the
/// file then never comes, so this is the only way to tell why.
///
/// No addresses, tokens or titles, as for the start times.
class SubtitleDownloadReport {
  SubtitleDownloadReport({required String languageCode, required bool picked}) {
    _lines.add('Untertitel laden: $languageCode, ${picked ? 'selbst ausgesucht' : 'bester Treffer'}');
  }

  final _lines = <String>[];
  final _clock = Stopwatch()..start();

  void _add(String line) => _lines.add('${_clock.elapsedMilliseconds} ms: $line');

  void version(int index, int count) {
    if (count > 1) _add('Version ${index + 1} von $count');
  }

  /// What the container at home said.
  void home(String answer) => _add('Heimserver: $answer');

  /// [earlier] is what the menu had found before.
  void searched(List<PlexSubtitleSearchResult> results, List<PlexSubtitleSearchResult>? earlier) {
    final same = earlier == null
        ? 'Suche im Menü lief noch oder fehlt'
        : earlier.map((result) => result.key).join() == results.map((result) => result.key).join()
        ? 'gleich wie im Menü'
        : earlier.firstOrNull?.key == results.firstOrNull?.key
        ? 'erster gleich wie im Menü, andere nicht'
        : 'erster anders als im Menü';
    _add('${results.length} Treffer, $same');
  }

  void asks(PlexSubtitleSearchResult result) => _add(
    [
      'Auftrag: ${result.providerTitle ?? 'ohne Anbieter'}',
      result.codec ?? 'ohne Format',
      result.languageCode ?? 'ohne Sprache',
      'Bewertung ${result.score?.round() ?? '-'}',
      if (result.perfectMatch) 'passt genau',
      if (result.hearingImpaired) 'für Hörgeschädigte',
      if (result.downloaded) 'laut Server schon geladen',
    ].join(', '),
  );

  void accepted() => _add('Server nimmt an');

  void failed(Object error) => _add(switch (error) {
    MediaServerHttpException(:final type, :final statusCode) => 'Fehler: ${type.name} ${statusCode ?? ''}'.trimRight(),
    _ => 'Fehler: ${error.runtimeType}',
  });

  /// What the server lists, [known] being the rows there were before.
  void listed(List<MediaSubtitleTrack> tracks, Set<int> known) {
    final files = [
      for (final track in tracks)
        if (track.isExternal)
          '${track.languageCode ?? track.language ?? '?'} ${track.codec ?? '?'}'
              '${known.contains(track.id) ? '' : ' neu'}${track.selected ? ' gewählt' : ''}',
    ];
    final line = '${tracks.length} gelistet, Dateien: ${files.isEmpty ? 'keine' : files.join(', ')}';
    if (_lines.last.endsWith(line)) return;
    _add(line);
  }

  void ended(String outcome) => _add('Ergebnis: $outcome');

  String get text => _lines.join('\n');

  void send() => StartReportUpload.send(text);
}
