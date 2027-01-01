part of '../../plex_client.dart';

mixin _PlexMetadataEditMethods on _PlexClientInternals {
  PlexApiCache get _cache;

  Future<bool> updateMetadata({
    required int sectionId,
    required String ratingKey,
    required int typeNumber,
    String? title,
    String? titleSort,
    String? originalTitle,
    String? originallyAvailableAt,
    String? contentRating,
    String? studio,
    String? tagline,
    String? summary,
    Map<String, ({List<String> current, List<String> original})>? tagChanges,
  }) async {
    final queryParameters = <String, dynamic>{'type': typeNumber, 'id': ratingKey};
    final deferredTagRemovals = <({String field, List<String> current, List<String> removed})>[];

    void addField(String name, String? value) {
      if (value == null) return;
      queryParameters['$name.value'] = value;
      queryParameters['$name.locked'] = '1';
    }

    addField('title', title);
    addField('titleSort', titleSort);
    addField('originalTitle', originalTitle);
    addField('originallyAvailableAt', originallyAvailableAt);
    addField('contentRating', contentRating);
    addField('studio', studio);
    addField('tagline', tagline);
    addField('summary', summary);

    if (tagChanges != null) {
      for (final entry in tagChanges.entries) {
        final field = entry.key;
        final current = entry.value.current;
        final original = entry.value.original;
        for (var index = 0; index < current.length; index++) {
          queryParameters['$field[$index].tag.tag'] = current[index];
        }
        final removedTags = original.where((tag) => !current.contains(tag)).toList();
        if (removedTags.any((tag) => tag.contains(','))) {
          // Plex's tag.tag- removes "comma separated tags" (developer.plex.tv)
          // and has no escape, so a tag containing a literal comma would be
          // split and could over-remove siblings matching its parts. Defer
          // such fields to one removal per request; every request restates
          // the kept tags, so the sequence converges in any order.
          deferredTagRemovals.add((field: field, current: current, removed: removedTags));
        } else if (removedTags.isNotEmpty) {
          // No pre-encoding: the HTTP transport encodes query values exactly
          // once, so encoding here would double-encode (e.g. spaces → %2520).
          queryParameters['$field[].tag.tag-'] = removedTags.join(',');
        }
        queryParameters['$field.locked'] = '1';
      }
    }

    final result = await _wrapBoolApiCall(
      () => _http.put('/library/sections/$sectionId/all', queryParameters: queryParameters),
      'Failed to update metadata',
    );
    if (!result) return false;
    for (final deferred in deferredTagRemovals) {
      for (final tag in deferred.removed) {
        final removed = await _wrapBoolApiCall(
          () => _http.put(
            '/library/sections/$sectionId/all',
            queryParameters: {
              'type': typeNumber,
              'id': ratingKey,
              for (var index = 0; index < deferred.current.length; index++)
                '${deferred.field}[$index].tag.tag': deferred.current[index],
              '${deferred.field}[].tag.tag-': tag,
              '${deferred.field}.locked': '1',
            },
          ),
          'Failed to update metadata',
        );
        if (!removed) return false;
      }
    }
    await _deleteMetadataEditCache(ratingKey);
    return true;
  }

  /// Custom fork: edits a collection (Plex type 18). With [sectionId] it uses
  /// the section endpoint like Plex Web; without, the item's own metadata
  /// endpoint. Only non-null fields are sent.
  Future<bool> updateCollectionMetadata({
    required String ratingKey,
    int? sectionId,
    String? title,
    String? titleSort,
    String? summary,
    ({List<String> current, List<String> original})? labels,
  }) async {
    final params = <String, dynamic>{};
    void addField(String name, String? value) {
      if (value == null) return;
      params['$name.value'] = value;
      params['$name.locked'] = '1';
    }

    addField('title', title);
    addField('titleSort', titleSort);
    addField('summary', summary);
    if (labels != null) {
      for (var index = 0; index < labels.current.length; index++) {
        params['label[$index].tag.tag'] = labels.current[index];
      }
      // Ignoring case: Plex capitalises labels, and "removing" the other
      // spelling would drop the label that is being kept.
      final kept = {for (final tag in labels.current) tag.toLowerCase()};
      final removed = labels.original.where((tag) => !kept.contains(tag.toLowerCase())).toList();
      if (removed.isNotEmpty) params['label[].tag.tag-'] = removed.join(',');
      params['label.locked'] = '1';
    }
    if (params.isEmpty) return true;

    final ok = await _wrapBoolApiCall(
      () => sectionId != null
          ? _http.put('/library/sections/$sectionId/all', queryParameters: {'type': 18, 'id': ratingKey, ...params})
          : _http.put('/library/metadata/$ratingKey', queryParameters: params),
      'Failed to update collection metadata',
    );
    if (ok) await _deleteMetadataEditCache(ratingKey);
    return ok;
  }

  Future<List<PlexMatchResult>> findMatches(
    String ratingKey, {
    String? title,
    String? year,
    String? agent,
    String? language,
  }) {
    final queryParameters = <String, dynamic>{
      'manual': 1,
      if (title != null && title.isNotEmpty) 'title': title,
      if (year != null && year.isNotEmpty) 'year': year,
      if (agent != null && agent.isNotEmpty) 'agent': agent,
      if (language != null && language.isNotEmpty) 'language': language,
    };
    return _wrapListApiCall<PlexMatchResult>(
      () => _getWithFailover('/library/metadata/$ratingKey/matches', queryParameters: queryParameters),
      (response) {
        final results = _getMediaContainer(response)?['SearchResult'];
        if (results is! List) return [];
        return results.map((json) => PlexMatchResult.fromJson(json as Map<String, dynamic>)).toList();
      },
      'Failed to search for matches',
    );
  }

  Future<bool> applyMatch(String ratingKey, {required String guid, String? name, String? year}) async {
    final queryParameters = <String, dynamic>{
      'guid': guid,
      if (name != null && name.isNotEmpty) 'name': name,
      if (year != null && year.isNotEmpty) 'year': year,
    };
    final result = await _wrapBoolApiCall(
      () => _http.put('/library/metadata/$ratingKey/match', queryParameters: queryParameters),
      'Failed to apply match',
    );
    if (result) await _deleteMetadataEditCache(ratingKey);
    return result;
  }

  Future<bool> unmatchItem(String ratingKey) async {
    final result = await _wrapBoolApiCall(
      () => _http.put('/library/metadata/$ratingKey/unmatch'),
      'Failed to unmatch item',
    );
    if (result) await _deleteMetadataEditCache(ratingKey);
    return result;
  }

  Future<List<Map<String, dynamic>>> getAvailableArtwork(String ratingKey, String element) async {
    try {
      final response = await _getWithFailover('/library/metadata/$ratingKey/$element');
      final metadata = _getMediaContainer(response)?['Metadata'];
      return metadata is List ? metadata.cast<Map<String, dynamic>>() : const [];
    } catch (e) {
      appLogger.e('Failed to get available artwork', error: e);
      return [];
    }
  }

  /// Custom fork: for each of [ids] how other services call the title, and
  /// whether its background was chosen by hand, in one request.
  Future<Map<String, ({ExternalIds ids, bool chosen})>> fetchBackgroundFacts(List<String> ids) async {
    final response = await _http.get(
      '/library/metadata/${ids.join(',')}',
      queryParameters: {
        'X-Plex-Container-Start': 0,
        'X-Plex-Container-Size': ids.length,
        'includeGuids': 1,
        'excludeElements':
            'Media,Image,Role,Director,Writer,Producer,Genre,Country,Collection,Label,Chapter,Marker,UltraBlurColors,Rating',
        'excludeFields': 'summary,tagline',
      },
    );
    final container = _getMediaContainer(response);
    if (container == null) throw StateError('No titles in the answer');
    return {
      for (final row in container['Metadata'] as List? ?? const [])
        if (row case {'ratingKey': final Object id})
          '$id': (
            ids: ExternalIds.fromGuids(
              row['Guid'] is List ? row['Guid'] as List : const [],
            ).fillFrom(ExternalIds.fromLegacyPlexGuid(row['guid'])),
            chosen: (row['Field'] is List ? row['Field'] as List : const []).any(
              (field) => field is Map && field['name'] == 'art' && const [true, 1, '1'].contains(field['locked']),
            ),
          ),
    };
  }

  /// Custom fork: the background Plex puts first among those it has for
  /// [ratingKey], null when it has none. Throws when it could not be asked.
  Future<String?> fetchBestBackground(String ratingKey) async {
    final container = _getMediaContainer(await _getWithFailover('/library/metadata/$ratingKey/arts'));
    if (container == null) throw StateError('No backgrounds in the answer');
    String? best;
    for (final row in container['Metadata'] as List? ?? const []) {
      if (row is! Map) continue;
      // The full picture; only an address the server can load itself.
      final path = [
        row['key'],
        row['thumb'],
      ].whereType<String>().where((path) => path.startsWith('/') || path.startsWith('http')).firstOrNull;
      if (path == null) continue;
      if (row['selected'] == true) return path;
      best ??= path;
    }
    return best;
  }

  Future<bool> setArtworkFromUrl(String ratingKey, String element, String url) async {
    final target = _artworkTarget(element);
    final result = await _wrapBoolApiCall(
      () => _http.put('/library/metadata/$ratingKey/$target', queryParameters: {'url': url}),
      'Failed to set artwork from URL',
    );
    if (result) await _deleteMetadataEditCache(ratingKey);
    return result;
  }

  Future<bool> uploadArtwork(String ratingKey, String element, List<int> bytes) async {
    final target = _artworkTarget(element);
    final result = await _wrapBoolApiCall(
      () => _http.put(
        '/library/metadata/$ratingKey/$target',
        body: bytes,
        headers: {'Content-Type': 'application/octet-stream', 'Content-Length': '${bytes.length}'},
      ),
      'Failed to upload artwork',
    );
    if (result) await _deleteMetadataEditCache(ratingKey);
    return result;
  }

  Future<Map<String, String>> getMetadataPrefs(String ratingKey) async {
    final response = await _getWithFailover(
      '/library/metadata/$ratingKey',
      queryParameters: const {'includePreferences': 1},
    );
    return PlexMetadataPreferences.fromMediaContainer(_getMediaContainer(response)).values;
  }

  Future<bool> updateMetadataPrefs(String ratingKey, Map<String, String> prefs) async {
    final result = await _wrapBoolApiCall(
      () => _http.put('/library/metadata/$ratingKey/prefs', queryParameters: prefs),
      'Failed to update metadata preferences',
    );
    if (result) await _deleteMetadataEditCache(ratingKey);
    return result;
  }

  String _artworkTarget(String element) {
    return element.endsWith('s') ? element.substring(0, element.length - 1) : element;
  }

  Future<void> _deleteMetadataEditCache(String ratingKey) async {
    try {
      await _cache.deleteForItem(ServerId(cacheServerId), ratingKey);
    } catch (e, st) {
      appLogger.w('Plex metadata edit cache invalidation failed', error: e, stackTrace: st);
    }
  }
}
