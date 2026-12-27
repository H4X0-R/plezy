import 'dart:async';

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
import '../utils/platform_http_client_stub.dart'
    if (dart.library.io) '../utils/platform_http_client_io.dart';
import '../utils/provider_extensions.dart';
import '../utils/video_player_navigation.dart';
import 'media_file_warmer.dart';
import 'plex_client.dart';
import 'settings_service.dart';

/// Custom fork: warms the files Play is likely to open next, so the picture
/// comes up faster (see [MediaFileWarmer]): the title of a detail page and the
/// Continue Watching row, whose cards play without a detail page.
///
/// One file at a time, only from a server in the home network, only files the
/// player opens as they are. The page asking for it owns the reading: another
/// page's request or [cancel] ends it.
class PlaybackPrewarmer {
  PlaybackPrewarmer._();

  static final PlaybackPrewarmer instance = PlaybackPrewarmer._();

  /// The server keeps the data in memory for a while; do not read it again.
  static const _again = Duration(minutes: 10);

  /// A server that fails this often in a row is left alone.
  static const _maxFailures = 2;

  /// Item and version → when its file was last read completely.
  final Map<String, DateTime> _warmedAt = {};
  _PrewarmJob? _job;

  /// Reads the files of [items] in the background, in that order, after
  /// [delay]. Asking again for the same items lets a running pass go on.
  void start(
    BuildContext context, {
    required Object owner,
    required List<MediaItem> items,
    Duration delay = Duration.zero,
  }) {
    final targets = _targets(context, items);
    final key = targets.map((target) => '${target.item.globalKey}@${target.position.inSeconds}').join('|');
    final running = _job;
    if (running != null && identical(running.owner, owner) && running.key == key) return;
    running?.cancel();
    _job = null;
    if (targets.isEmpty) return;
    final job = _job = _PrewarmJob(owner, key);
    unawaited(
      _runAll(job, targets, delay).whenComplete(() {
        if (identical(_job, job)) _job = null;
      }),
    );
  }

  /// Stops the reading [owner] started, e.g. when its page is left.
  void cancel(Object owner) {
    final job = _job;
    if (job == null || !identical(job.owner, owner)) return;
    _job = null;
    job.cancel();
  }

  /// The [items] the player would stream unchanged. Downloads, transcodes and
  /// anything on mobile data gain nothing from it.
  List<_PrewarmTarget> _targets(BuildContext context, List<MediaItem> items) {
    final settings = SettingsService.instanceOrNull;
    if (settings == null || (context.read<OfflineModeProvider?>()?.isCellularOnly ?? false)) return const [];
    final downloads = context.read<DownloadProvider?>();
    final targets = <_PrewarmTarget>[];
    for (final item in items) {
      if (item.kind != MediaKind.movie && item.kind != MediaKind.episode) continue;
      if (downloads?.isDownloaded(item.globalKey) ?? false) continue;
      final client = context.tryGetMediaClientForServer(serverIdOrNull(item.serverId));
      if (client is! PlexClient) continue;
      final quality = TranscodeQualityPreset.resolveStartupDefault(
        serverSupportsTranscoding: client.capabilities.videoTranscoding,
        onCellularOnly: false,
        cellularDefault: settings.read(SettingsService.cellularQualityPreset),
        generalDefault: settings.read(SettingsService.defaultQualityPreset),
      );
      if (!quality.isOriginal) continue;
      final resumeMs = context.readFreshWatchState(item).viewOffsetMs ?? 0;
      targets.add(_PrewarmTarget(client, item, Duration(milliseconds: resumeMs)));
    }
    return targets;
  }

  Future<void> _runAll(_PrewarmJob job, List<_PrewarmTarget> targets, Duration delay) async {
    if (delay > Duration.zero) await Future<void>.delayed(delay);
    var failures = 0;
    for (final target in targets) {
      if (job.isCancelled || failures >= _maxFailures) return;
      failures = await _run(job, target) ? 0 : failures + 1;
    }
  }

  /// Returns false when the server did not answer as expected.
  Future<bool> _run(_PrewarmJob job, _PrewarmTarget target) async {
    final _PrewarmTarget(:client, :item, :position) = target;
    final clock = Stopwatch()..start();
    try {
      // Same version, and the same request, as the player will use.
      final version = await resolveSavedMediaVersionFor(item);
      if (job.isCancelled) return true;
      final file = '${item.globalKey}:${version?.index ?? 0}:${version?.sourceId}';
      final now = DateTime.now();
      _warmedAt.removeWhere((_, at) => now.difference(at) >= _again);
      if (_warmedAt.containsKey(file)) return true;
      final data = await client.getVideoPlaybackData(
        item.id,
        mediaIndex: version?.index ?? 0,
        selectedMediaSourceId: version?.sourceId,
        preferredVersionSignature: version?.signature,
        position: position > Duration.zero ? position : null,
      );
      if (job.isCancelled || !data.hasValidVideoUrl) return true;
      final uri = Uri.parse(data.videoUrl!);
      if (!isHomeNetworkHost(uri.host)) return true;

      // A version stacked across several files resumes inside one of them.
      final partStart = data.mediaInfo?.partTimeline?.current.start ?? Duration.zero;
      final inFile = position - partStart;
      final httpClient = createPlatformClient();
      try {
        final warmer = MediaFileWarmer(client: httpClient, uri: uri, headers: client.streamHeaders);
        job.warmer = warmer;
        await warmer.run(position: inFile > Duration.zero ? inFile : Duration.zero);
        if (job.isCancelled) return true;
        _warmedAt[file] = now;
        appLogger.d(
          'Prewarmed item ${item.id}: ${warmer.bytesRead ~/ (1024 * 1024)} MB in ${clock.elapsedMilliseconds} ms '
          '(resume position: ${warmer.resumeRange != null})',
        );
      } finally {
        job.warmer = null;
        httpClient.close();
      }
      return true;
    } catch (e, stackTrace) {
      if (job.isCancelled) return true;
      appLogger.d('Prewarming item ${item.id} failed', error: e, stackTrace: stackTrace);
      return false;
    }
  }
}

class _PrewarmTarget {
  const _PrewarmTarget(this.client, this.item, this.position);

  final PlexClient client;
  final MediaItem item;
  final Duration position;
}

class _PrewarmJob {
  _PrewarmJob(this.owner, this.key);

  final Object owner;
  final String key;
  MediaFileWarmer? warmer;
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
    warmer?.cancel();
  }
}
