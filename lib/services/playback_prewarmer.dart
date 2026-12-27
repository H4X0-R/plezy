import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../media/ids.dart';
import '../media/media_item.dart';
import '../media/media_kind.dart';
import '../models/transcode_quality_preset.dart';
import '../providers/download_provider.dart';
import '../providers/offline_mode_provider.dart';
import '../providers/watch_state_store.dart';
import '../utils/app_logger.dart';
import '../utils/device_channel.dart';
import '../utils/formatters.dart' show formatDurationTimestamp;
import '../utils/platform_detector.dart';
import '../utils/platform_http_client_stub.dart' if (dart.library.io) '../utils/platform_http_client_io.dart';
import '../utils/provider_extensions.dart';
import '../utils/video_player_navigation.dart';
import 'media_file_warmer.dart';
import 'playback_start_trace.dart';
import 'plex_client.dart';
import 'settings_service.dart';
import 'start_cache.dart';
import 'start_circumstances.dart';

/// Custom fork: reads the start of the files Play is likely to open next, so
/// the picture comes up from memory (see [MediaFileWarmer], [StartCache]): the
/// title of a detail page and the first cards of Continue Watching, which play
/// without a detail page.
///
/// One file at a time, only from a server in the home network, only files the
/// player opens as they are. The page asking for it owns the reading: another
/// page's request, [cancel] or a starting video ends it.
class PlaybackPrewarmer {
  PlaybackPrewarmer._();

  static final PlaybackPrewarmer instance = PlaybackPrewarmer._();

  /// An unchanged file with an unchanged resume position is not read again
  /// before this has passed.
  static const _again = Duration(minutes: 30);

  /// Resume positions this close share the data that was read.
  static const _samePosition = Duration(seconds: 5);

  /// A server that fails this often in a row is left alone.
  static const _maxFailures = 2;

  /// What was read, for the player.
  late final StartCache cache = StartCache(
    maxBytes: (_onTv ? 48 : (defaultTargetPlatform == TargetPlatform.android ? 112 : 256)) * 1024 * 1024,
    onNote: PlaybackStartTrace.instance.mark,
  );

  static bool get _onTv => PlatformDetector.isTV();

  /// Item and version → what was last read completely.
  final Map<String, ({DateTime at, String file, Duration position, StartCacheEntry entry})> _warmed = {};
  _PrewarmJob? _job;

  /// The latest attempt per item, for [describe]. Newest last.
  final Map<String, _PrewarmRecord> _records = {};
  static const _maxRecords = 40;

  /// Why an item was not read at all, for [describe].
  final Map<String, String> _skipped = {};
  bool _playerWarmed = false;

  /// Counts every [cancel], for work that was under way when it was called.
  int _stops = 0;

  /// Reads the files of [items] in the background, in that order. While a pass
  /// of the same [owner] runs, only what is still waiting is replaced.
  void start(BuildContext context, {required Object owner, required List<MediaItem> items}) {
    _warmUpPlayer();
    final targets = _targets(context, items);
    final running = _job;
    if (running != null && identical(running.owner, owner)) {
      // The card with focus keeps its place in front.
      final first = running.waiting.where((target) => target.item.globalKey == running.prioritized).toList();
      running.waiting
        ..clear()
        ..addAll(first)
        ..addAll(
          targets.where(
            (target) =>
                target.item.globalKey != running.current?.item.globalKey &&
                !first.any((f) => f.item.globalKey == target.item.globalKey),
          ),
        );
      return;
    }
    running?.cancel();
    _job = null;
    if (targets.isNotEmpty) _begin(owner, targets);
  }

  /// Reads [item] now. A file being read is interrupted for it and comes again
  /// right after; an [item] that is already warm interrupts nothing.
  void prioritize(BuildContext context, {required Object owner, required MediaItem item}) {
    final target = _targets(context, [item]).firstOrNull;
    if (target != null) unawaited(_prioritize(owner, target));
  }

  Future<void> _prioritize(Object owner, _PrewarmTarget target) async {
    final stops = _stops;
    final version = await resolveSavedMediaVersionFor(target.item);
    // The page was left or a video started in the meantime.
    if (stops != _stops || _isWarm(target, version)) return;
    final running = _job;
    if (running == null) {
      _begin(owner, [target]);
      return;
    }
    final itemKey = target.item.globalKey;
    final current = running.current;
    if (!identical(running.owner, owner) || current?.item.globalKey == itemKey) return;
    running
      ..prioritized = itemKey
      ..waiting.removeWhere((waiting) => waiting.item.globalKey == itemKey)
      ..waiting.insertAll(0, [target, ?current?.again()]);
    current?.interrupted = true;
    running.warmer?.cancel();
  }

  /// How far reading [item] ahead has come, for the start times. Has to be
  /// asked before [cancelAll], which ends what is still running.
  String describe(MediaItem item) {
    final key = item.globalKey;
    final waiting = _job?.waiting.indexWhere((target) => target.item.globalKey == key) ?? -1;
    if (waiting >= 0) return 'nein, wartete noch (Platz ${waiting + 1})';
    final record = _records[key];
    if (record == null) return 'nein (${_skipped[key] ?? 'nicht angefragt'})';

    String decimal(double value) => value.toStringAsFixed(1).replaceFirst('.', ',');
    String seconds(Duration value) =>
        value.inMinutes >= 2 ? '${value.inMinutes} min' : '${decimal(value.inMilliseconds / 1000)} s';
    final warmer = record.warmer;
    final details = [
      if (warmer != null) '${decimal(warmer.bytesRead / (1024 * 1024))} MB',
      'in ${seconds(record.took ?? DateTime.now().difference(record.startedAt))}',
      if (warmer != null && warmer.answers.isNotEmpty)
        'Antworten ${warmer.answers.map((answer) => answer.inMilliseconds).join('/')} ms',
      if (warmer?.megabitsPerSecond case final speed?) '${speed.round()} Mbit/s',
      if (record.page case final page?) 'von $page',
      if (record.position > Duration.zero)
        warmer?.resumeRange != null
            ? 'Stelle ${formatDurationTimestamp(record.position)} gelesen'
            : 'Stelle ${formatDurationTimestamp(record.position)} fehlt',
    ].join(', ');
    return switch (record.result) {
      null => 'lief noch ($details)',
      'fertig' => 'fertig vor ${seconds(DateTime.now().difference(record.startedAt.add(record.took!)))} ($details)',
      final result => '$result ($details)',
    };
  }

  static String? _pageOf(Object owner) => owner is State ? startPageName(owner.widget) : null;

  /// Android loads libmpv and asks the audio service for the first time when a
  /// video starts. Both can be out of the way before.
  void _warmUpPlayer() {
    if (_playerWarmed || kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    _playerWarmed = true;
    unawaited(() async {
      try {
        playerWarmUpTook = Duration(milliseconds: await deviceChannel.invokeMethod<int>('warmUpPlayer') ?? 0);
      } catch (e) {
        appLogger.d('Player warm-up not available', error: e);
      }
    }());
  }

  /// How long loading the player ahead took; null while it has not happened.
  Duration? playerWarmUpTook;

  /// Stops the reading [owner] started, e.g. when its page is left.
  void cancel(Object owner) {
    _stops++;
    if (identical(_job?.owner, owner)) cancelAll();
  }

  /// Stops everything at once: a starting video needs the line for itself.
  void cancelAll() {
    _stops++;
    final job = _job;
    _job = null;
    job?.cancel();
  }

  /// The [items] the player would stream unchanged. Downloads, transcodes and
  /// anything on mobile data gain nothing from it.
  List<_PrewarmTarget> _targets(BuildContext context, List<MediaItem> items) {
    final settings = SettingsService.instanceOrNull;
    if (settings == null) return const [];
    void skip(MediaItem item, String reason) => _skipped[item.globalKey] = reason;
    if (context.read<OfflineModeProvider?>()?.isCellularOnly ?? false) {
      for (final item in items) {
        skip(item, 'Mobilfunk');
      }
      return const [];
    }
    final downloads = context.read<DownloadProvider?>();
    final targets = <_PrewarmTarget>[];
    for (final item in items) {
      if (item.kind != MediaKind.movie && item.kind != MediaKind.episode) continue;
      if (downloads?.isDownloaded(item.globalKey) ?? false) {
        skip(item, 'heruntergeladen');
        continue;
      }
      final client = context.tryGetMediaClientForServer(serverIdOrNull(item.serverId));
      if (client is! PlexClient) {
        skip(item, 'kein Plex-Server');
        continue;
      }
      final quality = TranscodeQualityPreset.resolveStartupDefault(
        serverSupportsTranscoding: client.capabilities.videoTranscoding,
        onCellularOnly: false,
        cellularDefault: settings.read(SettingsService.cellularQualityPreset),
        generalDefault: settings.read(SettingsService.defaultQualityPreset),
      );
      if (!quality.isOriginal) {
        skip(item, 'keine Originalqualität');
        continue;
      }
      final resumeMs = context.readFreshWatchState(item).viewOffsetMs ?? 0;
      targets.add(_PrewarmTarget(client, item, Duration(milliseconds: resumeMs)));
    }
    return targets;
  }

  void _begin(Object owner, List<_PrewarmTarget> targets) {
    final job = _job = _PrewarmJob(owner)..waiting.addAll(targets);
    unawaited(_work(job));
  }

  Future<void> _work(_PrewarmJob job) async {
    var failures = 0;
    while (!job.isCancelled && failures < _maxFailures && job.waiting.isNotEmpty) {
      final target = job.waiting.removeAt(0);
      // The cards behind must not push out the ones in front.
      if (job.keptBytes > cache.maxBytes * 3 ~/ 4 && target.item.globalKey != job.prioritized) {
        _skipped[target.item.globalKey] = 'Speicher voll';
        continue;
      }
      job.current = target;
      failures = await _read(job, target) ? 0 : failures + 1;
      job.current = null;
    }
    if (identical(_job, job)) _job = null;
  }

  static String _keyOf(_PrewarmTarget target, ResolvedMediaVersionPreference? version) =>
      '${target.item.globalKey}:${version?.index ?? 0}:${version?.sourceId}';

  bool _isWarm(_PrewarmTarget target, ResolvedMediaVersionPreference? version) {
    final last = _warmed[_keyOf(target, version)];
    if (last == null || last.entry.isDropped || DateTime.now().difference(last.at) >= _again) return false;
    final file = _fileOf(target.item, version?.index ?? 0);
    // Rows from some lists do not name the file.
    final sameFile = last.file.isEmpty || file.isEmpty || last.file == file;
    return sameFile && (last.position - target.position).abs() < _samePosition;
  }

  /// Names the file behind a version; Plex puts its time of change in there.
  static String _fileOf(MediaItem item, int versionIndex) {
    final versions = item.mediaVersions;
    if (versions == null || versionIndex < 0 || versionIndex >= versions.length) return '';
    return versions[versionIndex].parts.map((part) => part.streamPath ?? '').join('|');
  }

  /// Returns false when the server did not answer as expected.
  Future<bool> _read(_PrewarmJob job, _PrewarmTarget target) async {
    final _PrewarmTarget(:client, :item, :position) = target;
    final clock = Stopwatch()..start();
    bool stopped() => job.isCancelled || target.interrupted;
    _PrewarmRecord? record;
    void finish(String result) => record
      ?..result = result
      ..took = clock.elapsed;
    try {
      // Same version, and the same request, as the player will use.
      final version = await resolveSavedMediaVersionFor(item);
      if (stopped()) return true;
      if (_isWarm(target, version)) {
        job.entries.add(_warmed[_keyOf(target, version)]!.entry);
        return true;
      }
      record = _PrewarmRecord(position, page: _pageOf(job.owner));
      _records
        ..remove(item.globalKey)
        ..[item.globalKey] = record;
      if (_records.length > _maxRecords) _records.remove(_records.keys.first);
      final versionIndex = version?.index ?? 0;

      final data = await client.getVideoPlaybackData(
        item.id,
        mediaIndex: versionIndex,
        selectedMediaSourceId: version?.sourceId,
        preferredVersionSignature: version?.signature,
        position: position > Duration.zero ? position : null,
      );
      if (stopped() || !data.hasValidVideoUrl) {
        finish('abgebrochen');
        return true;
      }
      final uri = Uri.parse(data.videoUrl!);
      if (!isHomeNetworkHost(uri.host)) {
        finish('nein, Server nicht im Heimnetz');
        return true;
      }

      // A version stacked across several files resumes inside one of them.
      final partStart = data.mediaInfo?.partTimeline?.current.start ?? Duration.zero;
      final inFile = position - partStart;
      final entry = cache.open(uri);
      job.entries.add(entry);
      final httpClient = createPlatformClient();
      try {
        final warmer = MediaFileWarmer(client: httpClient, entry: entry, headers: client.streamHeaders, small: _onTv);
        job.warmer = warmer;
        record.warmer = warmer;
        final lengthMs = item.durationMs;
        await warmer.run(
          position: inFile > Duration.zero ? inFile : Duration.zero,
          length: lengthMs == null ? null : Duration(milliseconds: lengthMs),
        );
        if (stopped()) {
          finish('abgebrochen');
          return true;
        }
        finish('fertig');
        _warmed[_keyOf(target, version)] = (
          at: DateTime.now(),
          file: _fileOf(item, versionIndex),
          position: position,
          entry: entry,
        );
        appLogger.d(
          'Prewarmed item ${item.id}: ${warmer.bytesRead ~/ (1024 * 1024)} MB in ${clock.elapsedMilliseconds} ms '
          '(resume position: ${warmer.resumeRange != null})',
        );
      } finally {
        job.warmer = null;
        httpClient.close();
        cache.trim();
      }
      return true;
    } catch (e, stackTrace) {
      finish(stopped() ? 'abgebrochen' : 'fehlgeschlagen');
      if (stopped()) return true;
      appLogger.d('Prewarming item ${item.id} failed', error: e, stackTrace: stackTrace);
      return false;
    }
  }
}

class _PrewarmTarget {
  _PrewarmTarget(this.client, this.item, this.position);

  final PlexClient client;
  final MediaItem item;
  final Duration position;

  /// Stopped for another card; a copy of it waits in line.
  bool interrupted = false;

  _PrewarmTarget again() => _PrewarmTarget(client, item, position);
}

/// What became of reading one item ahead.
class _PrewarmRecord {
  _PrewarmRecord(this.position, {this.page});

  final DateTime startedAt = DateTime.now();
  final Duration position;

  /// The page that asked for it.
  final String? page;
  MediaFileWarmer? warmer;
  Duration? took;

  /// Null while it runs.
  String? result;
}

class _PrewarmJob {
  _PrewarmJob(this.owner);

  final Object owner;
  final List<_PrewarmTarget> waiting = [];

  /// The one being read.
  _PrewarmTarget? current;

  /// The item [PlaybackPrewarmer.prioritize] last moved to the front.
  String? prioritized;
  MediaFileWarmer? warmer;

  /// What this pass read or found still there.
  final Set<StartCacheEntry> entries = {};
  int get keptBytes => entries.fold(0, (sum, entry) => sum + entry.length);
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
    waiting.clear();
    warmer?.cancel();
  }
}
