part of '../video_controls.dart';

extension _PlexVideoControlsPlaybackExtrasMethods on _PlexVideoControlsState {
  Future<void> _loadPlaybackExtras({bool forceRefresh = false}) async {
    // Live TV metadata uses EPG rating keys, not library items
    if (widget.isLive) return;
    final loadKey = widget.metadata.globalKey;
    // Re-entrancy guard is per item: an in-place episode swap may start the
    // new item's load while the old item's is still in flight.
    if (_isLoadingExtras && _extrasLoadKey == loadKey) return;
    _isLoadingExtras = true;
    _extrasLoadKey = loadKey;

    final metadata = widget.metadata;
    final serverId = metadata.serverId;
    // Read providers before any await — `context` after an async gap is
    // a lint trigger and can crash if the widget unmounts mid-load.
    final client = serverId != null ? context.tryGetMediaClientForServer(ServerId(serverId)) : null;
    final database = context.read<AppDatabase>();

    try {
      final extras = await VideoControlsPlaybackExtrasLoader(
        metadata: metadata,
        database: database,
        client: client,
      ).load(forceRefresh: forceRefresh);
      // Discard stale responses — the item may have swapped mid-flight.
      if (extras != null && mounted && widget.metadata.globalKey == loadKey) {
        _applyPlaybackExtras(extras);
      }
    } finally {
      if (_extrasLoadKey == loadKey) _isLoadingExtras = false;
    }
  }

  void _applyPlaybackExtras(PlaybackExtras extras) {
    if (!mounted) return;
    _setControlsState(() {
      _chapters = extras.chapters;
      _markers = extras.markers;
      _chaptersLoaded = true;
      _markersLoaded = true;
    });
    _syncCurrentMarkerForCurrentPosition();
  }

  /// Custom fork: loads the cast for the content strip, once per item and only
  /// when the picture has been there for a while: a start waits for nothing.
  void _loadCastSoon() {
    if (widget.isLive || !_hasRenderedFirstFrame || _castKey == widget.metadata.globalKey) return;
    final key = _castKey = widget.metadata.globalKey;
    _castTimer?.cancel();
    _castTimer = Timer(const Duration(seconds: 2), () async {
      final metadata = widget.metadata;
      if (!mounted || metadata.globalKey != key) return;
      if (!_hasRenderedFirstFrame) {
        // The next video is on its way; its picture asks again.
        _castKey = null;
        return;
      }
      final serverId = metadata.serverId;
      final client = serverId == null ? null : context.tryGetMediaClientForServer(ServerId(serverId));
      final cast = client == null ? metadata.roles : await loadPlaybackCast(metadata, client);
      if (!mounted || widget.metadata.globalKey != key || cast == null || cast.isEmpty) return;
      _setControlsState(() => _cast = cast);
    });
  }
}
