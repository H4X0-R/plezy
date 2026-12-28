part of '../video_controls.dart';

extension _PlexVideoControlsNavigationMethods on _PlexVideoControlsState {
  Widget _buildDesktopControlsListener() {
    final playbackState = context.watch<PlaybackStateProvider>();
    final trackControlsState = _buildTrackControlsState(
      playbackState: playbackState,
      onToggleAlwaysOnTop: Platform.isMacOS ? null : _toggleAlwaysOnTop,
    );
    final useDpad = playerDirectionalNavigationEnabled();

    return _holdChromeWhilePressed(
      child: DesktopVideoControls(
        key: _desktopControlsKey,
        player: widget.player,
        volumeController: widget.volumeController,
        metadata: widget.metadata,
        onNext: _abandoningBurst(widget.onNext),
        onPrevious: _abandoningBurst(widget.onPrevious),
        onPlayPause: () => unawaited(_playOrPause()),
        chapters: _chapters,
        chaptersLoaded: _chaptersLoaded,
        showChapterMarkersOnTimeline: _showChapterMarkersOnTimeline,
        seekTimeSmall: _seekTimeSmall,
        onSeekToPreviousChapter: _seekToPreviousChapter,
        onSeekToNextChapter: _seekToNextChapter,
        onSeekBackward: () => unawaited(_seekByTime(forward: false)),
        onSeekForward: () => unawaited(_seekByTime(forward: true)),
        onSeek: _throttledSeek,
        onSeekEnd: _finalizeSeek,
        onScrubStart: _holdTimelineScrub,
        onScrubEnd: _releaseTimelineScrub,
        onSeekRequested: widget.onSeekRequested,
        getReplayIcon: getReplayIcon,
        getForwardIcon: getForwardIcon,
        onFocusActivity: _restartHideTimerForCurrentPlaybackState,
        onHideControls: _hideControlsFromKeyboard,
        trackControlsState: trackControlsState,
        onBack: widget.onBack,
        hasFirstFrame: widget.hasFirstFrame,
        thumbnailDataBuilder: widget.thumbnailDataBuilder,
        liveChannelName: widget.liveChannelName,
        captureBuffer: widget.captureBuffer,
        isAtLiveEdge: widget.isAtLiveEdge,
        liveEpochForPosition: widget.liveEpochForPosition,
        onLiveSeek: _liveSeekAbandoningBurst(widget.onLiveSeek),
        onLiveSeekBy: widget.onLiveSeekBy,
        onJumpToLive: _abandoningBurst(widget.onJumpToLive),
        useDpadNavigation: useDpad,
        serverId: widget.metadata.serverId,
        showQueueTab: playbackState.isQueueActive && widget.canNavigateMediaItems,
        cast: _cast,
        onQueueItemSelected: playbackState.isQueueActive && widget.canNavigateMediaItems ? _onQueueItemSelected : null,
        onCancelAutoHide: widget.chromeController.cancelAutoHide,
        onStartAutoHide: _startHideTimer,
        onSeekCompleted: widget.onSeekCompleted,
        onContentStripVisibilityChanged: (visible) {
          widget.chromeController.setContentStripVisible(visible);
        },
        chromeController: widget.chromeController,
      ),
    );
  }

  void _onQueueItemSelected(MediaItem item) {
    // Same contract as next/previous: the switch is asynchronous, so a burst
    // still armed here would debounce into a seek on the outgoing item.
    _hiddenSeek.cancel();
    _desktopControlsKey.currentState?.abandonPendingSeek();
    _dismissSkipFeedback();
    final videoPlayerState = context.findAncestorStateOfType<VideoPlayerScreenState>();
    videoPlayerState?.navigateToQueueItem(item);
  }

  /// Custom fork: [wanted] is what the server was asked for, [known] the rows
  /// there were before.
  Future<SubtitleDownloadApplyOutcome> _onSubtitleDownloaded({
    required String serverId,
    required String ratingKey,
    PlexSubtitleSearchResult? wanted,
    Set<int>? known,
    Duration patience = const Duration(seconds: 15),
    SubtitleDownloadReport? report,
  }) async {
    if (!mounted) return SubtitleDownloadApplyOutcome.unavailable;

    // Plex-only: the OpenSubtitles polling flow uses [getVideoPlaybackData]
    // and the Plex token. Jellyfin has no analogue and the entry point
    // (`subtitleSearchSupported`) is already gated on backend, but guard
    // here too in case a future caller wires the same handler elsewhere.
    if (widget.metadata.backend != MediaBackend.plex) return SubtitleDownloadApplyOutcome.unavailable;
    if (widget.metadata.serverId != serverId || widget.metadata.id != ratingKey) {
      return SubtitleDownloadApplyOutcome.superseded;
    }
    final switchSource = widget.onPlaybackSourceChanged;
    if (switchSource == null) return SubtitleDownloadApplyOutcome.unavailable;

    final itemKey = widget.metadata.globalKey;
    bool targetIsCurrent() =>
        mounted &&
        widget.metadata.globalKey == itemKey &&
        widget.metadata.serverId == serverId &&
        widget.metadata.id == ratingKey;

    try {
      final client = context.getPlexClientForServer(ServerId(serverId));

      // Plex's OpenSubtitles download is asynchronous: the PUT returns immediately
      // but the new stream entry shows up in metadata seconds later. Poll until it
      // appears. Up to 15s matches what Plex-web tolerates before giving up.
      // Snapshot the authoritative source IDs so we can identify the new
      // download without asking mpv to synchronously open its remote URL.
      final existingSourceIds = known ?? widget.sourceSubtitleTracks.map((track) => track.id).toSet();

      final deadline = clock.now().add(patience);
      MediaSubtitleTrack? newTrack;

      // Custom fork: ask sooner at first. The file is often there within a second.
      var wait = const Duration(milliseconds: 500);
      while (mounted && clock.now().isBefore(deadline)) {
        await Future.delayed(wait);
        if (wait < const Duration(seconds: 2)) wait += const Duration(milliseconds: 500);
        if (!mounted) return SubtitleDownloadApplyOutcome.superseded;

        try {
          if (!targetIsCurrent()) return SubtitleDownloadApplyOutcome.superseded;
          // forceRefresh: playback start left a fresh /library/metadata row in
          // the cache (and each network poll would re-stamp it), so a
          // cache-eligible read here would never observe the new stream.
          // The position keeps a stacked item on the file that is playing,
          // whose streams [existingSourceIds] came from.
          final data = await client.getVideoPlaybackData(
            ratingKey,
            mediaIndex: widget.selectedMediaIndex,
            position: widget.player.state.position,
            forceRefresh: true,
          );
          if (!targetIsCurrent()) return SubtitleDownloadApplyOutcome.superseded;
          if (data.mediaInfo == null) continue;

          final tracks = data.mediaInfo!.subtitleTracks;
          report?.listed(tracks, existingSourceIds);
          newTrack = findNewExternalSubtitleTrack(tracks, existingSourceIds, sourceKey: wanted?.key);
          if (newTrack != null) break;
        } catch (e) {
          appLogger.w('Subtitle download poll iteration failed', error: e);
          if (!targetIsCurrent()) return SubtitleDownloadApplyOutcome.superseded;
        }
      }

      if (!targetIsCurrent()) return SubtitleDownloadApplyOutcome.superseded;
      if (newTrack == null) return SubtitleDownloadApplyOutcome.timedOut;
      final outcome = await switchSource(
        newSubtitleChoice: PlaybackSourceSubtitleChoice.source(newTrack.id),
        addedSubtitle: newTrack,
      );
      return subtitleDownloadApplyOutcomeFor(outcome);
    } catch (e) {
      appLogger.w('Failed to refresh subtitles after download', error: e);
      return SubtitleDownloadApplyOutcome.failed;
    }
  }

  /// Custom fork, see [SubtitleDownloader]. One after the other: each waits for
  /// the server to list one new file.
  void _downloadSubtitle(PlexSubtitleSearchResult? picked, {required String languageCode, required String id}) {
    final serverId = widget.metadata.serverId;
    final ratingKey = widget.metadata.id;
    if (serverId == null || !_subtitleDownloads.add(id)) return;
    showAppSnackBar(context, 'Untertitel wird geladen …');
    final before = _subtitleDownload;
    _subtitleDownload = () async {
      final report = SubtitleDownloadReport(languageCode: languageCode, picked: picked != null);
      String? failure;
      try {
        await before;
        if (!mounted) return;
        failure = await _fetchSubtitle(
          picked,
          serverId: serverId,
          ratingKey: ratingKey,
          languageCode: languageCode,
          report: report,
        );
      } catch (e) {
        appLogger.w('Subtitle not downloaded', error: e);
        report.failed(e);
        failure = t.videoControls.subtitleDownloadFailed;
      } finally {
        _subtitleDownloads.remove(id);
        if (failure != null && mounted) showErrorSnackBar(context, failure);
        report.send();
      }
    }();
  }

  /// Asks the server for [picked], or for the best in [languageCode], and for
  /// the next best while none comes. Returns what to tell when that failed.
  Future<String?> _fetchSubtitle(
    PlexSubtitleSearchResult? picked, {
    required String serverId,
    required String ratingKey,
    required String languageCode,
    required SubtitleDownloadReport report,
  }) async {
    final client = context.getPlexClientForServer(ServerId(serverId));
    report.version(widget.selectedMediaIndex, widget.availableVersions.length);
    final online = OnlineSubtitles.instance;
    final List<PlexSubtitleSearchResult> wanted;
    if (picked != null) {
      wanted = [picked];
    } else {
      List<PlexSubtitleSearchResult>? earlier;
      unawaited(
        online.known(client, ratingKey, languageCode)?.then<void>((results) => earlier = results, onError: (_) {}),
      );
      // Asked anew, as it may be long since the menu did, and for another
      // language since.
      final results = await online.search(client, ratingKey, languageCode, again: true);
      report.searched(results, earlier);
      wanted = online.worthTrying(results);
    }

    bool isCurrent() => mounted && widget.metadata.serverId == serverId && widget.metadata.id == ratingKey;
    if (!isCurrent()) return null;
    // One asked for first may still come while the next is waited for.
    final known = widget.sourceSubtitleTracks.map((track) => track.id).toSet();
    var failure = t.videoControls.noSubtitlesFound;
    for (final (index, result) in wanted.indexed) {
      if (!mounted) return null;
      if (index > 0) {
        // Something else was picked meanwhile, and waits.
        if (_subtitleDownloads.length > 1) return null;
        showAppSnackBar(context, 'Der nächste Untertitel wird versucht …');
      }
      report.asks(result);
      try {
        await client.downloadSubtitle(
          ratingKey,
          key: result.key,
          codec: result.codec ?? 'srt',
          language: result.languageCode ?? languageCode,
          hearingImpaired: result.hearingImpaired,
          forced: result.forced,
          providerTitle: result.providerTitle ?? '',
        );
      } on MediaServerHttpException catch (e) {
        // Refused, which says nothing about the others. Out of reach, it does.
        if (e.statusCode == null) rethrow;
        report.failed(e);
        online.neverCame(result);
        failure = t.videoControls.subtitleDownloadFailed;
        if (!isCurrent()) return null;
        continue;
      }
      report.accepted();
      final outcome = await _onSubtitleDownloaded(
        serverId: serverId,
        ratingKey: ratingKey,
        wanted: result,
        known: known,
        patience: Duration(seconds: index < wanted.length - 1 ? 7 : 20),
        report: report,
      );
      report.ended(outcome.name);
      if (!isCurrent()) return null;
      switch (outcome) {
        case SubtitleDownloadApplyOutcome.applied || SubtitleDownloadApplyOutcome.superseded:
          return null;
        case SubtitleDownloadApplyOutcome.timedOut:
          online.neverCame(result);
          failure = t.videoControls.subtitleDownloadTimedOut;
        case _:
          return t.videoControls.subtitleDownloadedNotApplied;
      }
    }
    return failure;
  }

  /// Request a version, quality preset, audio stream, or source subtitle reload.
  /// The owning player screen decides how to apply it so controls do not own
  /// player lifecycle/navigation policy.
  Future<void> _switchVersionAndQuality({
    int? newMediaIndex,
    TranscodeQualityPreset? newPreset,
    int? newAudioStreamId,
    PlaybackSourceSubtitleChoice? newSubtitleChoice,
  }) async {
    final onPlaybackSourceChanged = widget.onPlaybackSourceChanged;
    if (onPlaybackSourceChanged == null) return;
    try {
      await onPlaybackSourceChanged(
        newMediaIndex: newMediaIndex,
        newPreset: newPreset,
        newAudioStreamId: newAudioStreamId,
        newSubtitleChoice: newSubtitleChoice,
      );
    } catch (e) {
      if (mounted) {
        showErrorSnackBar(context, t.messages.errorLoading(error: localizedErrorReason(e)));
      }
    }
  }
}
