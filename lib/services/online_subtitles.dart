import 'dart:async';

import 'package:clock/clock.dart';

import '../models/plex/plex_subtitle_search_result.dart';
import '../utils/app_logger.dart';
import 'plex_client.dart';

/// Custom fork: what the internet has for a video in a language, the best
/// first, for the player's menu to offer without a search page.
class OnlineSubtitles {
  static final OnlineSubtitles instance = OnlineSubtitles._();

  OnlineSubtitles._();

  static const _lasts = Duration(minutes: 30);

  final Map<String, ({DateTime at, Future<List<PlexSubtitleSearchResult>> results})> _found = {};

  /// The files the server was asked for and never came up with.
  final Set<String> _failed = {};

  static String _key(PlexClient client, String ratingKey, String languageCode) =>
      '${client.scopedServerId}/$ratingKey/$languageCode';

  /// What an earlier [search] is finding, or has found.
  Future<List<PlexSubtitleSearchResult>>? known(PlexClient client, String ratingKey, String languageCode) =>
      _found[_key(client, ratingKey, languageCode)]?.results;

  /// Empty when there is none. A search that failed is tried again next time.
  /// With [again] the server is asked even if the answer is known.
  Future<List<PlexSubtitleSearchResult>> search(
    PlexClient client,
    String ratingKey,
    String languageCode, {
    bool again = false,
  }) {
    final key = _key(client, ratingKey, languageCode);
    final known = _found[key];
    if (!again && known != null && clock.now().difference(known.at) < _lasts) return known.results;
    final search = client.searchSubtitles(ratingKey, language: languageCode).then(rank);
    _found[key] = (at: clock.now(), results: search);
    unawaited(
      search.then<void>(
        (_) {},
        onError: (Object e) {
          appLogger.d('No subtitle found', error: e);
          if (identical(_found[key]?.results, search)) _found.remove(key);
        },
      ),
    );
    return search;
  }

  /// The first few of [ranked] worth a try. Those that never came are last.
  List<PlexSubtitleSearchResult> worthTrying(List<PlexSubtitleSearchResult> ranked) => [
    for (final failed in [false, true])
      for (final result in ranked)
        if (_failed.contains(result.key) == failed) result,
  ].take(3).toList();

  void neverCame(PlexSubtitleSearchResult result) => _failed.add(result.key);

  /// One made for exactly this file comes first, then the better score. Those
  /// that describe the sounds only if need be, those that hold only the foreign
  /// parts never.
  static List<PlexSubtitleSearchResult> rank(List<PlexSubtitleSearchResult> results) {
    final usable = [
      for (final result in results)
        if (result.key.isNotEmpty && !result.forced) result,
    ].indexed.toList();
    usable.sort((a, b) {
      final order = _compare(b.$2, a.$2);
      // Alike, they stay in the order of the server.
      return order != 0 ? order : a.$1.compareTo(b.$1);
    });
    return [for (final (_, result) in usable) result];
  }

  static int _compare(PlexSubtitleSearchResult a, PlexSubtitleSearchResult b) {
    int flag(bool a, bool b) => a == b ? 0 : (a ? 1 : -1);
    final match = flag(a.perfectMatch, b.perfectMatch);
    if (match != 0) return match;
    final score = (a.score ?? 0).compareTo(b.score ?? 0);
    if (score != 0) return score;
    return flag(b.hearingImpaired, a.hearingImpaired);
  }
}
