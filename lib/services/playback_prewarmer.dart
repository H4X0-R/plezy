import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../media/ids.dart';
import '../media/media_item.dart';
import '../media/media_kind.dart';
import '../media/media_server_user_profile.dart';
import '../media/media_source_info.dart';
import '../models/plex/plex_video_playback_data.dart';
import '../models/shader_preset.dart';
import '../models/transcode_quality_preset.dart';
import '../providers/account_preferences_controller.dart';
import '../providers/download_provider.dart';
import '../providers/offline_mode_provider.dart';
import '../providers/shader_provider.dart';
import '../providers/watch_state_store.dart';
import '../utils/app_logger.dart';
import '../utils/connectivity_link_type.dart';
import '../utils/device_channel.dart';
import '../utils/formatters.dart' show formatDurationTimestamp;
import '../utils/platform_detector.dart';
import '../utils/platform_http_client_stub.dart' if (dart.library.io) '../utils/platform_http_client_io.dart';
import '../utils/provider_extensions.dart';
import '../utils/video_player_navigation.dart';
import 'connectivity_probe.dart';
import 'cover_scores.dart';
import 'found_backgrounds.dart';
import 'home_trailer.dart';
import 'media_file_warmer.dart';
import 'playback_coordinator.dart';
import 'playback_start_trace.dart';
import 'playback_subtitle_resolver.dart';
import 'playback_track_preview.dart';
import 'plex_client.dart';
import 'scoped_player_prefs.dart';
import 'settings_service.dart';
import 'spare_player.dart';
import 'start_cache_worker.dart';
import 'start_circumstances.dart';
import 'start_subtitles.dart';

/// Custom fork: reads the start of the files Play is likely to open next, so
/// the picture comes up from memory (see [MediaFileWarmer], [StartCacheWorker]): the
/// title of a detail page, the first cards of Continue Watching, which play
/// without a detail page, on a TV the film or episode the focus rests on, and
/// the episode after the one playing.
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

  /// How old what the server said may be when it does not answer at a start.
  static const _standsInFor = Duration(hours: 12);

  /// Resume positions this close share the data that was read. Further apart
  /// another keyframe may lie between them, and with what the file's index said
  /// still here reading the new place takes next to nothing.
  static const _samePosition = Duration(milliseconds: 500);

  /// A server that fails this often in a row is left alone.
  static const _maxFailures = 2;

  /// What the server said about an item, tracks included, is asked for again
  /// when its card comes up after this long.
  static Duration get _answerLasts => Duration(minutes: _onTv ? 4 : 2);

  /// Item → when the server last told of it, and by which client.
  final Map<String, ({DateTime at, PlexClient client, PlexVideoPlaybackData? data})> _answers = {};

  /// What was read, for the player.
  late final StartCacheWorker cache = _createCache();

  /// The subtitle files next to the videos.
  final StartSubtitles subtitles = StartSubtitles();

  static final int _maxCacheBytes =
      (_onTv ? 48 : (defaultTargetPlatform == TargetPlatform.android ? 112 : 256)) * 1024 * 1024;

  static StartCacheWorker _createCache() {
    final onNote = PlaybackStartTrace.instance.mark;
    final factory = isolateClientFactory();
    return factory == null
        ? StartCacheWorker.local(maxBytes: _maxCacheBytes, createClient: createPlatformClient, onNote: onNote)
        : StartCacheWorker.isolated(maxBytes: _maxCacheBytes, createClient: factory, onNote: onNote);
  }

  /// Drops what was read of the file at [source], because playing it from
  /// memory failed.
  void forget(Uri source) {
    cache.forget(source);
    _held = {..._held}..remove(StartCacheWorker.keyOf(source));
  }

  /// Files in the cache and their size there, as of the last reading.
  Map<String, int> _held = const {};
  int _nextWarm = 0;

  static bool get _onTv => PlatformDetector.isTV();

  /// Item → the file that was last read ahead for it. Newest last.
  final Map<String, Uri> _sources = {};

  /// The address [item] plays from memory at, or null when nothing of it was
  /// read ahead. The same one the player gets when it opens the item.
  Future<Uri?> addressAhead(MediaItem item) async {
    if (debugAddressAhead case final answer?) return answer(item);
    final source = _sources[item.globalKey];
    return source == null ? null : await cache.addressFor(source);
  }

  @visibleForTesting
  Future<Uri?> Function(MediaItem item)? debugAddressAhead;

  /// Item and version → what was last read completely.
  final Map<String, ({DateTime at, String file, Duration position, String held})> _warmed = {};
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
    // The card with the focus is on a page this one has covered.
    if (!identical(_resting?.owner, owner)) _stopResting();
    final targets = _targets(context, items);
    _want(owner, _likeliest(targets));
    final running = _job;
    // The card's film is being read when its page opens: it goes on, for the
    // page.
    if (running != null && !identical(running.owner, owner)) {
      final reading = running.current;
      final first = targets.firstOrNull;
      if (reading != null && first != null && !reading.isInterrupted && reading.covers(first)) {
        running
          ..owner = owner
          ..prioritized = null;
      }
    }
    if (running != null && identical(running.owner, owner)) {
      // The card with focus keeps its place in front.
      final first = running.waiting.where((target) => target.item.globalKey == running.prioritized).toList();
      final trailers = running.waiting.where((target) => target.isTrailer && !first.contains(target)).toList();
      running.waiting
        ..clear()
        ..addAll(first)
        ..addAll(
          targets.where(
            (target) =>
                !(running.current?.covers(target) ?? false) &&
                !first.any((f) => f.item.globalKey == target.item.globalKey),
          ),
        )
        ..addAll(trailers);
      return;
    }
    running?.cancel();
    _job = null;
    if (targets.isNotEmpty) _begin(owner, targets);
  }

  /// Reads the start of [trailer] after everything else [owner] asked for. It
  /// comes from the internet, where the way to it alone takes a second.
  void addTrailer(BuildContext context, {required Object owner, required MediaItem trailer}) {
    final target = _targets(context, [trailer], trailers: true).firstOrNull;
    if (target == null) return;
    final running = _job;
    if (running == null) return _begin(owner, [target]);
    if (!identical(running.owner, owner) || (running.current?.covers(target) ?? false)) return;
    running.waiting
      ..removeWhere((waiting) => waiting.isTrailer)
      ..add(target);
  }

  /// How old what the server said about a following episode may be when it
  /// starts: longer than most episodes last.
  static const _followsWithin = Duration(hours: 3);

  /// Reads the start of [item], which follows the video that is playing.
  /// [version] is what the player is going to ask for. With
  /// [keepServerAnswer] it need not ask the server again when the time comes.
  void readNext(
    BuildContext context, {
    required Object owner,
    required MediaItem item,
    required ResolvedMediaVersionPreference version,
    required bool keepServerAnswer,
  }) {
    final target = _targets(context, [item]).firstOrNull;
    if (target == null) return;
    _job?.cancel();
    _begin(owner, [target.following(version, keepServerAnswer: keepServerAnswer)]);
  }

  /// Reads [item] now. A file being read is interrupted for it and comes again
  /// right after; an [item] that is already warm interrupts nothing.
  void prioritize(BuildContext context, {required Object owner, required MediaItem item}) {
    final target = _targets(context, [item]).firstOrNull;
    if (target == null) return;
    _want(owner, target);
    unawaited(_prioritize(owner, target));
  }

  /// The title that is going to be played if any is, by the page showing it.
  ({Object owner, _PrewarmTarget target})? _wanted;

  /// The item last in focus, or played.
  String? _lastWanted;

  /// Of a list the one last in focus, or else the first. Its place to go on
  /// from may have changed.
  _PrewarmTarget? _likeliest(List<_PrewarmTarget> targets) =>
      targets.where((target) => target.item.globalKey == _lastWanted).firstOrNull ?? targets.firstOrNull;

  void _want(Object owner, _PrewarmTarget? target) {
    _lastWanted = target?.item.globalKey ?? _lastWanted;
    final last = _wanted;
    if (target == null || !(last?.target.covers(target) ?? false)) _endStandBy();
    _wanted = target == null ? null : (owner: owner, target: target);
  }

  void _endStandBy() {
    _wanted = null;
    if (SparePlayer.onTv) unawaited(SparePlayer.instance.endStandBy());
  }

  /// [target] can be played from memory. If it is the one in focus, the spare
  /// player of a TV opens it up to its first picture.
  void _standBy(_PrewarmTarget target) {
    final wanted = _wanted?.target;
    if (!SparePlayer.onTv || wanted == null || target.isTrailer || !wanted.covers(target)) return;
    unawaited(
      SparePlayer.instance.standBy(
        '${wanted.item.globalKey}@${wanted.position.inMilliseconds}',
        () => _standByFileOf(wanted),
      ),
    );
  }

  /// What the page is going to open [target] with.
  Future<StandByFile?> _standByFileOf(_PrewarmTarget target) async {
    // Two 4K decoders at a time are too much for a stick.
    await _warmUpsEnd().timeout(const Duration(seconds: 5), onTimeout: () => const []);
    final answer = _answers[target.item.globalKey];
    final data = answer?.data;
    final source = Uri.tryParse(data?.videoUrl ?? '');
    final info = data?.mediaInfo;
    if (answer == null || source == null || info == null || info.partTimeline != null) return null;
    final address = await cache.addressFor(source);
    if (address == null) return null;
    final subtitle = PlaybackSubtitleResolver.resolve(
      metadata: target.item,
      mediaInfo: info,
      sidecars: [
        for (final row in info.subtitleTracks)
          if (row.isExternal) ?answer.client.externalSubtitleSidecar(row),
      ],
      profileSettings: target.profile,
      isTranscoding: false,
    );
    return (
      address: address,
      headers: answer.client.streamHeaders,
      start: target.position,
      audioTrack: expectedAudioTrackNumber(target.item, info, profile: target.profile),
      subtitleTrack: subtitle.primarySidecar != null
          ? null
          : expectedSubtitleTrackNumber(info, subtitle.primarySourceStreamId),
      video: info.displayCriteria,
    );
  }

  /// The menu of [item] is open, and offers to play it from the beginning. So
  /// far only the place to resume from was read.
  void menuOpened(BuildContext context, MediaItem item) {
    final target = _targets(context, [item]).firstOrNull;
    if (target == null || target.position == Duration.zero) return;
    unawaited(_prioritize(_job?.owner ?? _FocusedCard(), target.fromTheBeginning()));
  }

  Future<void> _prioritize(Object owner, _PrewarmTarget target) async {
    final stops = _stops;
    final version = await resolveSavedMediaVersionFor(target.item);
    // The page was left or a video started in the meantime.
    if (stops != _stops) return;
    if (_isWarm(target, version)) {
      cache.keep(_warmed[_keyOf(target, version)]!.held);
      await _refreshAnswer(target, version);
      return _standBy(target);
    }
    final itemKey = target.item.globalKey;
    final running = _job;
    if (running == null) {
      _begin(owner, [target], prioritized: itemKey);
      return;
    }
    if (!identical(running.owner, owner)) return;
    running.prioritized = itemKey;
    final current = running.current;
    if (current?.item.globalKey == itemKey) return;
    running
      ..waiting.removeWhere((waiting) => waiting.item.globalKey == itemKey)
      ..waiting.insertAll(0, [target, ?current?.again()]);
    current?.interrupt();
    running.stopReading?.call();
  }

  /// How long the focus stays on a card that is meant.
  static const _focusRest = Duration(milliseconds: 500);
  ({Object owner, Timer timer})? _resting;

  /// Reads [item] once the focus has rested on its card for a moment; null
  /// when the focus has left. A page with a list of its own in [start] is the
  /// [owner]. Others name themselves as [from], and only a TV reads for them;
  /// they have to call [focusLeft] when they go.
  void focusOn(BuildContext context, MediaItem? item, {Object? owner, Object? from, Duration rest = _focusRest}) {
    assert((owner == null) != (from == null));
    _resting?.timer.cancel();
    _resting = null;
    if (item == null || (item.kind != MediaKind.movie && item.kind != MediaKind.episode)) return;
    if (owner == null && !_onTv) return;
    if (_wanted case final wanted? when wanted.target.item.globalKey != item.globalKey) _endStandBy();
    _resting = (
      owner: owner ?? from!,
      timer: Timer(rest, () {
        _resting = null;
        if (!context.mounted) return;
        if (owner == null) {
          start(context, owner: _FocusedCard(), items: [item]);
        } else {
          prioritize(context, owner: owner, item: item);
        }
      }),
    );
  }

  /// The focus has left [from], or [from] is gone.
  void focusLeft(Object from) {
    if (identical(_resting?.owner, from)) _stopResting();
  }

  void _stopResting() {
    _resting?.timer.cancel();
    _resting = null;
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
    final progress = record.progress;
    final details = [
      if (progress != null) '${decimal(progress.bytes / (1024 * 1024))} MB',
      'in ${seconds(record.took ?? DateTime.now().difference(record.startedAt))}',
      if (progress != null && progress.answers.isNotEmpty)
        'Antworten ${progress.answers.map((answer) => answer.inMilliseconds).join('/')} ms',
      // The server answers at once and then has to get at the file.
      if (progress != null && progress.longestWait >= _slowData) 'Daten erst nach ${seconds(progress.longestWait)}',
      if (progress?.megabitsPerSecond case final speed?) '${speed.round()} Mbit/s',
      if (progress != null && progress.breaks > 0) '${progress.breaks}-mal abgerissen',
      if (record.page case final page?) 'von $page',
      if (record.position > Duration.zero)
        progress?.hasResume ?? false
            ? 'Stelle ${formatDurationTimestamp(record.position)} gelesen'
            : 'Stelle ${formatDurationTimestamp(record.position)} fehlt',
    ].join(', ');
    return switch (record.result) {
      null => 'lief noch ($details)',
      'fertig' => 'fertig vor ${seconds(DateTime.now().difference(record.startedAt.add(record.took!)))} ($details)',
      final result => '$result ($details)',
    };
  }

  /// Waiting this long for the first bytes is worth a mention.
  static const _slowData = Duration(milliseconds: 200);

  static String? _pageOf(Object owner) => switch (owner) {
    State() => startPageName(owner.widget),
    _FocusedCard() => 'Kachel im Fokus',
    _ => null,
  };

  /// Android loads libmpv and asks the audio service for the first time when a
  /// video starts. Both can be out of the way before.
  void _warmUpPlayer() {
    if (SparePlayer.isSupported) {
      final view = WidgetsBinding.instance.platformDispatcher.views.firstOrNull;
      SparePlayer.instance.prepare(size: view?.physicalSize, devicePixelRatio: view?.devicePixelRatio);
    }
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    if (_playerWarmed) return _warmUpPicture();
    _playerWarmed = true;
    _playerWarming = () async {
      try {
        // A TV opens another output for sound it passes on undecoded.
        final dolby = _onTv && (SettingsService.instanceOrNull?.read(SettingsService.audioPassthrough) ?? false);
        final times = await deviceChannel.invokeMapMethod<String, int>('warmUpPlayer', {'dolby': dolby}) ?? const {};
        final details = [
          if (times['dolbyFirst'] case final first?) 'Dolby $first/${times['dolbySecond']} ms',
          if (_onTv) 'Decoder ${times['decoder']} ms',
        ];
        _playerTook = '${times['total']} ms${details.isEmpty ? '' : ' (${details.join(', ')})'}';
      } catch (e) {
        appLogger.d('Player warm-up not available', error: e);
      }
    }();
    _warmUpPicture();
  }

  Future<void>? _playerWarming;

  static const _pictureChannel = MethodChannel('plezy/tv_warm_up');

  /// What a 4K HDR picture prepared may be taken away again in the meantime.
  static const _pictureLasts = Duration(minutes: 30);

  /// A TV gets hold of the memory for 4K HDR pictures with the first film that
  /// needs it, which took 1.6 s. A tiny one goes ahead of it, unseen.
  void _warmUpPicture() {
    final last = _pictureAt;
    // Not beside a playing video, whose decoder it could take away.
    if (!_onTv || _pictureWarming != null || PlaybackCoordinator.instance.hasVideoSession) return;
    if (SparePlayer.instance.isStandingBy) return;
    if (last != null && DateTime.now().difference(last) < _pictureLasts) return;
    final videos = _videosStarted;
    _pictureWarming = () async {
      String? result;
      try {
        await _playerWarming;
        final took = videos == _videosStarted ? await _pictureChannel.invokeMethod<int>('start') : null;
        final stopped = took == null && videos != _videosStarted;
        result = stopped ? 'abgebrochen' : (took == null ? 'ohne Ergebnis' : '$took ms');
        // One that was stopped is made up for after the video.
        _pictureAt = stopped ? null : DateTime.now();
      } catch (e) {
        appLogger.d('No picture decoded ahead', error: e);
        _pictureAt = DateTime.now();
      }
      _pictureTook = result;
      _pictureWarming = null;
    }();
  }

  Future<void>? _pictureWarming;
  DateTime? _pictureAt;
  String? _pictureTook;
  int _videosStarted = 0;

  /// Completes once the player is no longer being loaded ahead. Meanwhile a
  /// TV's only output for undecoded sound may be taken, and a video would have
  /// to do without it.
  /// The same goes for its decoder.
  Future<void> untilPlayerLoaded() async {
    await _warmUpsEnd().timeout(const Duration(milliseconds: 1500), onTimeout: () => const []);
  }

  Future<void> _warmUpsEnd() => Future.wait([?_playerWarming, ?_pictureWarming]);

  /// How long loading the player ahead took; null while it has not happened.
  String? get playerWarmUp {
    final player = _playerTook;
    final picture = _pictureTook;
    if (player != null && _pictureWarming != null) return '$player, 4K-Bild lief noch';
    if (player == null || picture == null) return player;
    final at = _pictureAt;
    return '$player, 4K-Bild $picture${at == null ? '' : ' vor ${DateTime.now().difference(at).inMinutes} min'}';
  }

  String? _playerTook;

  @visibleForTesting
  void debugForgetWarmUp() {
    _playerWarmed = false;
    _playerWarming = _pictureWarming = null;
    _playerTook = _pictureTook = null;
    _pictureAt = null;
  }

  /// Stops the reading [owner] started, e.g. when its page is left.
  void cancel(Object owner) {
    _stops++;
    focusLeft(owner);
    if (identical(_wanted?.owner, owner)) _endStandBy();
    if (identical(_job?.owner, owner)) cancelAll();
  }

  /// Another page covers that of [owner]. It may be the one of the card with
  /// the focus, so that card's file is read to the end.
  void leave(Object owner) {
    final job = _job;
    final reading = job?.current;
    if (job == null || !identical(job.owner, owner) || reading == null || reading.item.globalKey != job.prioritized) {
      return cancel(owner);
    }
    _stops++;
    _stopResting();
    job
      ..owner = _FocusedCard()
      ..waiting.clear();
  }

  /// A video starts, and needs the line and the decoder for itself. When it is
  /// the [item] being read, that goes on for the player, over the connection
  /// that is open already; everything else ends.
  void videoStarts([MediaItem? item]) {
    _videosStarted++;
    SparePlayer.instance.videoComes();
    _wanted = null;
    _lastWanted = item?.globalKey ?? _lastWanted;
    CoverScores.instance.videoStarts();
    FoundBackgrounds.instance.videoStarts();
    if (_pictureWarming != null) unawaited(_pictureChannel.invokeMethod<void>('stop').catchError((_) {}));
    final reading = _job?.current;
    if (item != null && reading != null && !reading.isTrailer && reading.item.globalKey == item.globalKey) {
      _job!.handOver?.call();
    }
    cancelAll();
  }

  bool _watchesLinks = false;

  /// From outside, the reading would go on over mobile data once the Wi-Fi is
  /// out of reach. In the home network the server is out of reach then.
  void _stopOnMobileData() {
    if (_watchesLinks) return;
    _watchesLinks = true;
    ConnectivityProbe.changes.listen((links) {
      if (!links.hasWifiOrEthernet) cancelAll();
    });
  }

  /// Stops all reading at once.
  void cancelAll() {
    _stops++;
    _stopResting();
    final job = _job;
    _job = null;
    job?.cancel();
  }

  /// The [items] the player would stream unchanged. Downloads, transcodes and
  /// anything on mobile data gain nothing from it.
  List<_PrewarmTarget> _targets(BuildContext context, List<MediaItem> items, {bool trailers = false}) {
    final settings = SettingsService.instanceOrNull;
    if (settings == null) return const [];
    void skip(MediaItem item, String reason) => _skipped[item.globalKey] = reason;
    if (context.read<OfflineModeProvider?>()?.isCellularOnly ?? false) {
      for (final item in items) {
        skip(item, 'Mobilfunk');
      }
      return const [];
    }
    final onWifi = context.read<OfflineModeProvider?>()?.hasWifiOrEthernet ?? false;
    final downloads = context.read<DownloadProvider?>();
    final profile = context.read<AccountPreferencesController?>()?.activePreferences;
    final targets = <_PrewarmTarget>[];
    for (final item in items) {
      if (!trailers && item.kind != MediaKind.movie && item.kind != MediaKind.episode) continue;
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
      targets.add(
        _PrewarmTarget(
          client,
          item,
          Duration(milliseconds: resumeMs),
          preset: _presetFor(context, item),
          isTrailer: trailers,
          fromOutside: onWifi,
          profile: profile,
        ),
      );
    }
    return targets;
  }

  /// The shader preset the player page is going to use, for a rehearsal.
  static ShaderPreset _presetFor(BuildContext context, MediaItem item) {
    if (!SparePlayer.rehearses) return ShaderPreset.none;
    final id = ScopedPlayerPrefs.resolve(ScopedPlayerPrefs.shaderPreset, item);
    return context.read<ShaderProvider?>()?.findPresetById(id) ?? ShaderPreset.none;
  }

  /// Has the spare player show the start of what was read, for the kinds of
  /// picture it has not shown yet.
  Future<void> _rehearse(List<_Rehearsal> read) async {
    final stops = _stops;
    final ambientLighting = SettingsService.instanceOrNull?.read(SettingsService.ambientLighting) ?? false;
    for (final (:uri, :start, :format, :preset) in read) {
      if (stops != _stops) return;
      final address = await cache.addressFor(uri);
      if (address == null || stops != _stops) continue;
      await SparePlayer.instance.rehearse(
        address: address,
        start: start,
        format: format,
        preset: preset,
        ambientLighting: ambientLighting,
      );
    }
  }

  void _begin(Object owner, List<_PrewarmTarget> targets, {String? prioritized}) {
    final job = _job = _PrewarmJob(owner)
      ..prioritized = prioritized
      ..waiting.addAll(targets);
    unawaited(_work(job));
  }

  Future<void> _work(_PrewarmJob job) async {
    var failures = 0;
    while (!job.isCancelled && failures < _maxFailures && job.waiting.isNotEmpty) {
      final target = job.waiting.removeAt(0);
      // The cards behind must not push out the ones in front.
      final kept = job.files.fold(0, (sum, file) => sum + (_held[file] ?? 0));
      if (kept > _maxCacheBytes * 2 ~/ 3 && target.item.globalKey != job.prioritized) {
        _skipped[target.item.globalKey] = 'Speicher voll';
        continue;
      }
      job.current = target;
      failures = await _read(job, target) ? 0 : failures + 1;
      job.current = null;
    }
    if (identical(_job, job)) _job = null;
    if (!job.isCancelled && job.read.isNotEmpty) await _rehearse(job.read);
  }

  /// Asks the server again about an item whose file is still here, so that play
  /// need not. Nothing else is read.
  Future<void> _refreshAnswer(_PrewarmTarget target, ResolvedMediaVersionPreference? version) async {
    final _PrewarmTarget(:client, :item, :position) = target;
    final last = _answers[item.globalKey];
    if (last != null && DateTime.now().difference(last.at) < _answerLasts) return;
    _answers[item.globalKey] = (at: DateTime.now(), client: client, data: last?.data);
    try {
      final data = await client.getVideoPlaybackData(
        item.id,
        mediaIndex: version?.index ?? 0,
        selectedMediaSourceId: version?.sourceId,
        preferredVersionSignature: version?.signature,
        position: position > Duration.zero ? position : null,
        forceRefresh: true,
      );
      _answers[item.globalKey] = (at: DateTime.now(), client: client, data: data);
      await _fetchSubtitles(client, data);
    } catch (e) {
      if (last == null) {
        _answers.remove(item.globalKey);
      } else {
        _answers[item.globalKey] = last;
      }
      appLogger.d('Item ${item.id} not refreshed', error: e);
    }
  }

  Future<void> _fetchSubtitles(PlexClient client, PlexVideoPlaybackData data) => subtitles.fetch([
    for (final row in data.mediaInfo?.subtitleTracks ?? const <MediaSubtitleTrack>[])
      if (row.isExternal)
        if (client.externalSubtitleSidecar(row)?.track.uri case final url?) (url: url, codec: row.codec),
  ], download: client.downloadExternalSubtitle);

  /// [item] starts: what the server said when it was read ahead still does,
  /// rather than have the start wait for the same again. A choice of tracks
  /// made on this device since counts, and a second try asks the server.
  ///
  /// What it said longer ago only stands in for a server that does not answer
  /// at once, because its disks are asleep.
  void acceptAnswerFor(MediaItem item) {
    final answer = _answers[item.globalKey];
    if (answer == null) return;
    if (SettingsService.instanceOrNull?.read(SettingsService.followServerTrackSelections) ?? true) return;
    if (DateTime.now().difference(answer.at) < _again) {
      answer.client.acceptOlderPlaybackData(item.id, _again);
    } else {
      answer.client.acceptOlderPlaybackDataWhenSlow(item.id, _standsInFor);
    }
  }

  /// Lets [by] pass since the server was asked.
  @visibleForTesting
  void debugAgeAnswers(Duration by) =>
      _answers.updateAll((_, last) => (at: last.at.subtract(by), client: last.client, data: last.data));

  static String _keyOf(_PrewarmTarget target, ResolvedMediaVersionPreference? version) =>
      '${target.item.globalKey}:${version?.index ?? 0}:${version?.sourceId}';

  bool _isWarm(_PrewarmTarget target, ResolvedMediaVersionPreference? version) {
    final last = _warmed[_keyOf(target, version)];
    if (last == null || !_held.containsKey(last.held) || DateTime.now().difference(last.at) >= _again) return false;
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
    bool stopped() => (job.isCancelled && !target.isHandedOver) || target.isInterrupted;
    _PrewarmRecord? record;
    void finish(String result) => record
      ?..result = result
      ..took = clock.elapsed;
    try {
      // Same version, and the same request, as the player will use.
      final version = target.version ?? await resolveSavedMediaVersionFor(item);
      if (stopped()) return true;
      if (_isWarm(target, version)) {
        final held = _warmed[_keyOf(target, version)]!.held;
        job.files.add(held);
        cache.keep(held);
        if (!target.keepServerAnswer) await _refreshAnswer(target, version);
        if (target.keepServerAnswer) client.acceptOlderPlaybackData(item.id, _followsWithin);
        _standBy(target);
        return true;
      }
      record = _PrewarmRecord(position, page: _pageOf(job.owner));
      _records
        ..remove(item.globalKey)
        ..[item.globalKey] = record;
      if (_records.length > _maxRecords) _records.remove(_records.keys.first);
      final versionIndex = version?.index ?? 0;

      // The next one does not wait for the answer about one given up.
      final data = await Future.any<PlexVideoPlaybackData?>([
        client.getVideoPlaybackData(
          item.id,
          mediaIndex: versionIndex,
          selectedMediaSourceId: version?.sourceId,
          preferredVersionSignature: version?.signature,
          position: position > Duration.zero ? position : null,
        ),
        target.interruption.then((_) => null),
      ]);
      if (stopped() || data == null || !data.hasValidVideoUrl) {
        finish('abgebrochen');
        return true;
      }
      if (target.keepServerAnswer) client.acceptOlderPlaybackData(item.id, _followsWithin);
      var uri = Uri.parse(data.videoUrl!);
      if (!isHomeNetworkHost(uri.host)) {
        if (!target.fromOutside || client.goesThroughRelay()) {
          finish(target.fromOutside ? 'nein, nur über das Plex-Relay erreichbar' : 'nein, von außen ohne WLAN');
          return true;
        }
        _stopOnMobileData();
      }
      // The address carries the token; the provider of the trailers, where Plex
      // sends the reader on to, is not to get it with the headers.
      final isTrailer = HomeTrailer.isTrailer(uri);
      if (HomeTrailer.isNeededFor(uri)) {
        final address = await HomeTrailer.addressFor(uri, headers: client.streamHeaders);
        if (stopped() || address == null) {
          finish(address == null ? 'nein, Trailer nicht gefunden' : 'abgebrochen');
          return true;
        }
        uri = address;
      }
      _answers[item.globalKey] = (at: DateTime.now(), client: client, data: data);
      // Beside the film: the server may have to work on them for a while.
      unawaited(_fetchSubtitles(client, data));

      // A version stacked across several files resumes inside one of them.
      final partStart = data.mediaInfo?.partTimeline?.current.start ?? Duration.zero;
      final inFile = position - partStart;
      final file = StartCacheWorker.keyOf(uri);
      job.files.add(file);
      // Opened ahead, a file goes with the headers of the one still running. No
      // trailer may get those.
      _sources.remove(item.globalKey);
      if (!isTrailer) _sources[item.globalKey] = uri;
      if (_sources.length > _maxRecords) _sources.remove(_sources.keys.first);
      final id = ++_nextWarm;
      job
        ..stopReading = (() => cache.cancel(id))
        ..handOver = () {
          target.isHandedOver = true;
          cache.handOver(id);
        };
      final lengthMs = item.durationMs;
      final outcome = await cache.warm((
        id: id,
        source: uri,
        headers: isTrailer ? const <String, String>{} : client.streamHeaders,
        position: inFile > Duration.zero ? inFile : Duration.zero,
        length: lengthMs == null ? null : Duration(milliseconds: lengthMs),
        small: _onTv,
      ), onProgress: (progress) => record?.progress = progress);
      job
        ..stopReading = null
        ..handOver = null;
      record.progress = outcome.progress;
      _held = outcome.held;
      if (stopped() || outcome.cancelled) {
        finish('abgebrochen');
        return true;
      }
      if (outcome.error case final error?) {
        finish('fehlgeschlagen');
        appLogger.d('Prewarming item ${item.id} failed', error: error);
        return false;
      }
      finish('fertig');
      if (SparePlayer.rehearses && !isTrailer) {
        final versions = item.mediaVersions;
        final picture = versions != null && versionIndex < versions.length ? versions[versionIndex] : null;
        final colors = data.mediaInfo?.displayCriteria;
        job.read.add((
          uri: uri,
          start: inFile > Duration.zero ? inFile : Duration.zero,
          format:
              '${picture?.videoCodec} ${picture?.width}x${picture?.height} '
              '${colors?.transfer} ${colors?.primaries} ${colors?.doviProfile}',
          preset: target.preset,
        ));
      }
      _warmed[_keyOf(target, version)] = (
        at: DateTime.now(),
        file: _fileOf(item, versionIndex),
        position: position,
        held: file,
      );
      appLogger.d(
        'Prewarmed item ${item.id}: ${outcome.progress.bytes ~/ (1024 * 1024)} MB in ${clock.elapsedMilliseconds} ms '
        '(resume position: ${outcome.progress.hasResume})',
      );
      _standBy(target);
      return true;
    } catch (e, stackTrace) {
      finish(stopped() ? 'abgebrochen' : 'fehlgeschlagen');
      if (stopped()) return true;
      appLogger.d('Prewarming item ${item.id} failed', error: e, stackTrace: stackTrace);
      return false;
    }
  }
}

/// Owns the reading for a card with the focus, on a page that asks for nothing.
class _FocusedCard {}

typedef _Rehearsal = ({Uri uri, Duration start, String format, ShaderPreset preset});

class _PrewarmTarget {
  _PrewarmTarget(
    this.client,
    this.item,
    this.position, {
    this.preset = ShaderPreset.none,
    this.version,
    this.keepServerAnswer = false,
    this.isTrailer = false,
    this.fromOutside = false,
    this.profile,
  });

  final PlexClient client;
  final MediaItem item;
  final Duration position;
  final ShaderPreset preset;

  /// The version to read; null for the one remembered for the item.
  final ResolvedMediaVersionPreference? version;
  final bool keepServerAnswer;

  /// Read after all others.
  final bool isTrailer;

  /// Also when the server is not in the home network: on Wi-Fi or a cable,
  /// never on mobile data.
  final bool fromOutside;

  /// Chooses the tracks, as it does for the player.
  final MediaServerUserProfile? profile;

  /// The player has started with it, and it is read on for that.
  bool isHandedOver = false;

  final Completer<void> _interruption = Completer<void>();

  /// Stopped for another card, with a copy of it waiting in line, or for good.
  bool get isInterrupted => _interruption.isCompleted;
  Future<void> get interruption => _interruption.future;

  void interrupt() {
    if (!isInterrupted) _interruption.complete();
  }

  /// Whether reading this one makes reading [other] needless.
  bool covers(_PrewarmTarget other) =>
      item.globalKey == other.item.globalKey && (position - other.position).abs() < PlaybackPrewarmer._samePosition;

  _PrewarmTarget again() => _PrewarmTarget(
    client,
    item,
    position,
    preset: preset,
    version: version,
    keepServerAnswer: keepServerAnswer,
    isTrailer: isTrailer,
    fromOutside: fromOutside,
    profile: profile,
  );

  _PrewarmTarget fromTheBeginning() => _PrewarmTarget(
    client,
    item,
    Duration.zero,
    preset: preset,
    version: version,
    keepServerAnswer: keepServerAnswer,
    fromOutside: fromOutside,
    profile: profile,
  );

  _PrewarmTarget following(ResolvedMediaVersionPreference version, {required bool keepServerAnswer}) => _PrewarmTarget(
    client,
    item,
    position,
    preset: preset,
    version: version,
    keepServerAnswer: keepServerAnswer,
    fromOutside: fromOutside,
    profile: profile,
  );
}

/// What became of reading one item ahead.
class _PrewarmRecord {
  _PrewarmRecord(this.position, {this.page});

  final DateTime startedAt = DateTime.now();
  final Duration position;

  /// The page that asked for it.
  final String? page;
  WarmProgress? progress;
  Duration? took;

  /// Null while it runs.
  String? result;
}

class _PrewarmJob {
  _PrewarmJob(this.owner);

  Object owner;
  final List<_PrewarmTarget> waiting = [];

  /// The one being read.
  _PrewarmTarget? current;

  /// The item [PlaybackPrewarmer.prioritize] last moved to the front.
  String? prioritized;

  /// Ends the reading that is under way.
  void Function()? stopReading;

  /// Leaves the reading that is under way to the player.
  void Function()? handOver;

  /// Files this pass read or found still there, by [StartCacheWorker.keyOf].
  final Set<String> files = {};

  /// What this pass read, in that order.
  final List<_Rehearsal> read = [];
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() {
    _cancelled = true;
    waiting.clear();
    if (current?.isHandedOver ?? false) return;
    current?.interrupt();
    stopReading?.call();
  }
}
