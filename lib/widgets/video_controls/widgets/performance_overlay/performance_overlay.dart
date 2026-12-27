import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:material_symbols_icons/symbols.dart';

import '../../../../i18n/strings.g.dart';
import '../../../../mpv/mpv.dart';
import '../../../../services/custom_updater.dart' show customBuildNumber, customFlavor;
import '../../../../services/playback_start_trace.dart';
import '../../../../widgets/app_icon.dart';
import 'performance_stats.dart';
import 'performance_stats_service.dart';
import 'phone_debug_card.dart';
import 'tv_debug_card.dart';

/// A toggleable overlay displaying real-time video player performance statistics.
///
/// Shows a single card with two columns of metrics organized by section.
/// Positioned in the top-left corner of the video player.
class PlayerPerformanceOverlay extends StatefulWidget {
  final Player player;

  /// Whether the card is actually visible. Auto-hide fades the overlay out
  /// without unmounting it, so the State survives; without this gate the
  /// 500 ms stats poll kept issuing ~37 blocking native property reads per
  /// tick behind a fully transparent widget.
  final bool active;

  /// Whether the server is transcoding this stream, or null when the stream
  /// has no server play method (live TV, offline playback).
  final bool? isTranscoding;

  const PlayerPerformanceOverlay({super.key, required this.player, required this.active, this.isTranscoding});

  @override
  State<PlayerPerformanceOverlay> createState() => _PlayerPerformanceOverlayState();
}

class _PlayerPerformanceOverlayState extends State<PlayerPerformanceOverlay> {
  late final PerformanceStatsService _statsService;
  PerformanceStats _stats = const PerformanceStats.empty();
  bool _copied = false;
  Timer? _copiedTimer;

  @override
  void initState() {
    super.initState();
    _statsService = PerformanceStatsService(widget.player);
    _statsService.statsStream.listen((stats) {
      if (mounted) {
        setState(() {
          _stats = stats;
        });
      }
    });
    if (widget.active) _statsService.startPolling();
  }

  @override
  void didUpdateWidget(PlayerPerformanceOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active == oldWidget.active) return;
    // The last values stay on the card while it fades out; only the polling
    // stops.
    if (widget.active) {
      _statsService.startPolling();
    } else {
      _statsService.stopPolling();
    }
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _statsService.dispose();
    super.dispose();
  }

  List<_Section> _sections() {
    final isMpv = _stats.playerType == 'mpv';

    final trace = PlaybackStartTrace.instance;
    return [
      // Custom fork: how long the start took, step by step.
      if (trace.steps.isNotEmpty)
        _buildSection(Symbols.timer_rounded, 'Start', [
          _metric('Gesamt', PlaybackStartTrace.format(trace.total)),
          for (final (label, time) in trace.lines) _metric(label, time),
          // In full: from a TV they can only be photographed.
          for (final (label, value) in trace.facts) _Metric(label, value, maxLines: 4),
        ], action: _buildCopyButton()),
      _buildSection(Symbols.videocam_rounded, t.fileInfo.video, [
        _metric(t.fileInfo.codec, _stats.videoCodec ?? t.common.notAvailable),
        _metric(t.fileInfo.resolution, _stats.resolution),
        if (_stats.hasValidVideoFps) _metric(t.performanceOverlay.fps, _stats.videoFpsFormatted),
        if (_stats.hasValidVideoBitrate) _metric(t.fileInfo.bitrate, _stats.videoBitrateFormatted),
        _metric(t.performanceOverlay.decoder, _stats.hwdecFormatted),
        if (!isMpv && _stats.videoDecoderName != null) _metric(t.performanceOverlay.rawDecoder, _stats.videoDecoderRaw),
        if (!isMpv) _metric(t.performanceOverlay.tunneling, _stats.tunneledPlaybackFormatted),
        if (_stats.aspectName != null && _stats.aspectName!.isNotEmpty)
          _metric(t.performanceOverlay.aspect, _stats.aspectName!),
        if (_stats.rotate != null && _stats.rotate != 0) _metric(t.performanceOverlay.rotation, _stats.rotateFormatted),
        if (_stats.dvSourceProfile != null) _metric(t.performanceOverlay.dvSource, _stats.dvSourceProfileFormatted),
        if (_stats.hasDvPlaybackPath) _metric(t.performanceOverlay.dvPath, _stats.dvPlaybackPathFormatted),
        if (_stats.dvConversionActive) _metric(t.performanceOverlay.p7Conversion, _stats.dvConversionFormatted),
      ]),
      _buildSection(Symbols.volume_up_rounded, t.fileInfo.audio, [
        if (_stats.audioCodec != null) _metric(t.fileInfo.codec, _stats.audioCodec!),
        if (_stats.audioPassthrough) _metric(t.performanceOverlay.passthrough, _stats.audioPassthroughFormatted),
        _metric(t.performanceOverlay.sampleRate, _stats.sampleRateFormatted),
        _metric(t.fileInfo.channels, _stats.audioChannels ?? t.common.notAvailable),
        if (_stats.hasValidAudioBitrate) _metric(t.fileInfo.bitrate, _stats.audioBitrateFormatted),
        if (!isMpv && _stats.audioDecoderName != null)
          _metric(t.performanceOverlay.decoder, _stats.audioDecoderFormatted),
      ]),
      if (isMpv)
        _buildSection(Symbols.palette_rounded, t.performanceOverlay.color, [
          _metric(t.performanceOverlay.pixelFormat, _stats.pixelformat ?? t.common.notAvailable),
          if (_stats.hwPixelformat != null && _stats.hwPixelformat != _stats.pixelformat)
            _metric(t.performanceOverlay.hwFormat, _stats.hwPixelformat!),
          _metric(t.performanceOverlay.matrix, _stats.colormatrix ?? t.common.notAvailable),
          _metric(t.performanceOverlay.primaries, _stats.primaries ?? t.common.notAvailable),
          _metric(t.performanceOverlay.transfer, _stats.gamma ?? t.common.notAvailable),
        ]),
      _buildSection(Symbols.speed_rounded, t.performanceOverlay.performance, [
        if (isMpv) _metric(t.performanceOverlay.renderFps, _stats.actualFpsFormatted),
        if (isMpv) _metric(t.performanceOverlay.displayFps, _stats.displayFpsFormatted),
        if (isMpv) _metric(t.performanceOverlay.avSync, _stats.avsyncFormatted),
        _metric(t.performanceOverlay.dropped, _stats.droppedFramesFormatted),
        if (_stats.dvConversionActive) _metric(t.performanceOverlay.dvRpus, _stats.dvRpuCountFormatted),
        if (_stats.dvConversionActive) _metric(t.performanceOverlay.dvRpuAverage, _stats.dvAvgRpuConversionFormatted),
        if (_stats.dvConversionActive)
          _metric(t.performanceOverlay.dvSampleAverage, _stats.dvAvgSampleProcessingFormatted),
      ]),
      if (_stats.hasHdrMetadata)
        _buildSection(Symbols.hdr_on_rounded, t.videoSettings.hdr, [
          if (_stats.maxLuma != null) _metric(t.performanceOverlay.maxLuma, _stats.maxLumaFormatted),
          if (_stats.minLuma != null) _metric(t.performanceOverlay.minLuma, _stats.minLumaFormatted),
          if (_stats.maxCll != null) _metric(t.performanceOverlay.maxCll, _stats.maxCllFormatted),
          if (_stats.maxFall != null) _metric(t.performanceOverlay.maxFall, _stats.maxFallFormatted),
        ]),
      _buildSection(Symbols.memory_rounded, t.performanceOverlay.buffer, [
        _metric(t.fileInfo.duration, _stats.cacheDurationFormatted),
        if (isMpv) _metric(t.performanceOverlay.cacheUsed, _stats.cacheUsedFormatted),
        if (isMpv) _metric(t.performanceOverlay.cacheLimit, _stats.cacheLimitFormatted),
        if (!isMpv && _stats.hasValidBufferLimits)
          _metric(t.performanceOverlay.cacheLimit, _stats.bufferLimitsFormatted),
        if (isMpv) _metric(t.performanceOverlay.speed, _stats.cacheSpeedFormatted),
      ]),
      _buildSection(Symbols.apps_rounded, t.performanceOverlay.app, [
        _metric(t.performanceOverlay.player, _stats.playerTypeFormatted),
        if (widget.isTranscoding case final transcoding?)
          _metric(t.performanceOverlay.playMethod, transcoding ? t.fileInfo.transcoding : t.fileInfo.directPlay),
        _metric(t.performanceOverlay.memory, _stats.appMemoryFormatted),
        _metric(t.performanceOverlay.uiFps, _stats.uiFpsFormatted),
      ]),
    ];
  }

  @override
  Widget build(BuildContext context) {
    if (PhoneDebugCard.isUsed) return _buildPhoneCard();
    if (TvDebugCard.isUsed) {
      return TvDebugCard(
        video: '${_stats.videoCodec ?? t.common.notAvailable} ${_stats.resolution}',
        audio: '${_stats.audioCodec ?? t.common.notAvailable}${_stats.audioPassthrough ? ' (Durchleitung)' : ''}',
        dropped: _stats.droppedFramesFormatted,
      );
    }
    final sections = _sections();

    return LayoutBuilder(
      builder: (context, constraints) {
        // On height-limited screens (landscape phones) widen the card so the Wrap
        // packs sections side by side instead of stacking into an off-screen column.
        final compactHeight = constraints.hasBoundedHeight && constraints.maxHeight < 500;
        final cardMaxWidth = compactHeight && constraints.hasBoundedWidth
            ? math.min(constraints.maxWidth, 560.0)
            : 400.0;

        // Text scaling only inflates the intrinsic size that FittedBox scales right
        // back down, trading layout sharpness for nothing on this diagnostics card.
        return MediaQuery.withNoTextScaling(
          // scaleDown is a no-op when the content fits; it only shrinks the card when
          // it would otherwise be clipped by the bounds set at the embed site.
          child: FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.topLeft,
            // Only the copy button takes clicks; everywhere else they go
            // through to the player underneath.
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: cardMaxWidth),
              child: Stack(
                children: [
                  Positioned.fill(
                    child: IgnorePointer(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.8),
                          borderRadius: const BorderRadius.all(Radius.circular(8)),
                          boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.3), blurRadius: 4)],
                        ),
                      ),
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.all(12),
                    child: Wrap(spacing: 24, runSpacing: 12, children: [...sections.map(_buildSectionColumn)]),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  /// Custom fork: only what matters, readable on a phone.
  Widget _buildPhoneCard() {
    final trace = PlaybackStartTrace.instance;
    final hasStart = trace.steps.isNotEmpty;
    final facts = Map.fromEntries(trace.facts.map((fact) => MapEntry(fact.$1, fact.$2)));
    final longest = trace.longestStep;
    return PhoneDebugCard(
      copied: _copied,
      onCopy: hasStart ? _copyStartTimes : null,
      lines: [
        if (hasStart) ...[
          if (facts['Ton bereit nach'] case final sound?) ('Ton nach', sound),
          // Without the details in brackets.
          if (facts['Vorgewärmt'] case final warm?) ('Vorgewärmt', warm.split(' (').first),
          if (longest != null) ('Längster Schritt', '${longest.$2}, ${longest.$1}'),
        ],
        (t.fileInfo.video, '${_stats.videoCodec ?? t.common.notAvailable} ${_stats.resolution}'),
        ('Verworfene Bilder', _stats.droppedFramesFormatted),
      ],
    );
  }

  _Section _buildSection(IconData icon, String title, List<_Metric> metrics, {Widget? action}) =>
      _Section(icon, title, metrics, action);

  Widget _buildSectionColumn(_Section section) {
    final _Section(:icon, :title, :metrics, :action) = section;
    return Column(
      crossAxisAlignment: .start,
      mainAxisSize: .min,
      children: [
        Row(
          mainAxisSize: .min,
          children: [
            IgnorePointer(
              child: Row(
                mainAxisSize: .min,
                children: [
                  AppIcon(icon, fill: 1, color: Colors.white70, size: 12),
                  const SizedBox(width: 4),
                  Text(
                    title,
                    style: const TextStyle(color: Colors.white, fontSize: 11, fontWeight: .w600),
                  ),
                ],
              ),
            ),
            ?action,
          ],
        ),
        const SizedBox(height: 4),
        IgnorePointer(
          child: Column(crossAxisAlignment: .start, mainAxisSize: .min, children: [...metrics.map(_buildMetricRow)]),
        ),
      ],
    );
  }

  /// Copies the start times; a tick confirms it for a moment.
  Widget _buildCopyButton() => MouseRegion(
    cursor: SystemMouseCursors.click,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _copyStartTimes,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: AppIcon(
          _copied ? Symbols.check_rounded : Symbols.content_copy_rounded,
          fill: 1,
          color: _copied ? Colors.greenAccent : Colors.white,
          size: 18,
        ),
      ),
    ),
  );

  Future<void> _copyStartTimes() async {
    final platform = customFlavor.isEmpty ? defaultTargetPlatform.name : customFlavor;
    final method = switch (widget.isTranscoding) {
      true => ', Transcoding',
      false => ', Direct Play',
      null => '',
    };
    final heading = 'Plezy Build $customBuildNumber ($platform, ${_stats.playerTypeFormatted}$method)';
    final details = [
      // The phone does not show these, so they have to be in the text.
      if (PhoneDebugCard.isUsed)
        for (final section in _sections().skip(1))
          '${section.title}: ${section.metrics.map((metric) => '${metric.label} ${metric.value}').join(', ')}',
    ];
    await Clipboard.setData(
      ClipboardData(
        text: PlaybackStartTrace.instance.report(heading: heading, details: details),
      ),
    );
    if (!mounted) return;
    setState(() => _copied = true);
    _copiedTimer?.cancel();
    _copiedTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Widget _buildMetricRow(_Metric metric) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Row(
        mainAxisSize: .min,
        children: [
          Text('${metric.label}: ', style: const TextStyle(color: Colors.white60, fontSize: 10)),
          Flexible(
            child: Text(
              metric.value,
              style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: .w500, fontFamily: 'monospace'),
              maxLines: metric.maxLines,
              overflow: .ellipsis,
            ),
          ),
        ],
      ),
    );
  }

  _Metric _metric(String label, String value) => _Metric(label, value);
}

class _Section {
  final IconData icon;
  final String title;
  final List<_Metric> metrics;
  final Widget? action;
  const _Section(this.icon, this.title, this.metrics, this.action);
}

class _Metric {
  final String label;
  final String value;
  final int maxLines;
  const _Metric(this.label, this.value, {this.maxLines = 1});
}
