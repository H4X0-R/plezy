import 'dart:async';

import 'package:clock/clock.dart';

import '../models/plex/plex_subtitle_search_result.dart';
import '../utils/app_logger.dart';
import 'plex_client.dart';

/// Custom fork: the best subtitle the internet has for a video in a language,
/// for the player's menu to offer without a search of its own.
class OnlineSubtitles {
  static final OnlineSubtitles instance = OnlineSubtitles._();

  OnlineSubtitles._();

  static const _lasts = Duration(minutes: 30);

  final Map<String, ({DateTime at, Future<PlexSubtitleSearchResult?> best})> _found = {};

  /// Null when there is none. A search that failed is tried again next time.
  Future<PlexSubtitleSearchResult?> best(PlexClient client, String ratingKey, String languageCode) {
    final key = '${client.scopedServerId}/$ratingKey/$languageCode';
    final known = _found[key];
    if (known != null && clock.now().difference(known.at) < _lasts) return known.best;
    final search = client.searchSubtitles(ratingKey, language: languageCode).then(pick);
    _found[key] = (at: clock.now(), best: search);
    unawaited(
      search.then<void>(
        (_) {},
        onError: (Object e) {
          appLogger.d('No subtitle searched ahead', error: e);
          if (identical(_found[key]?.best, search)) _found.remove(key);
        },
      ),
    );
    return search;
  }

  /// One made for exactly this file comes first, then the better score. Those
  /// that hold only the foreign parts, or describe the sounds, only if need be.
  static PlexSubtitleSearchResult? pick(List<PlexSubtitleSearchResult> results) {
    PlexSubtitleSearchResult? best;
    for (final result in results) {
      if (result.key.isEmpty || result.forced) continue;
      if (best == null || _compare(result, best) > 0) best = result;
    }
    return best;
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
