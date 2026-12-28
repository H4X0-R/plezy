import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:plezy/utils/formatters.dart';

import '../../../media/media_item.dart';
import '../../../i18n/strings.g.dart';
import '../../../mpv/mpv.dart';
import '../../../services/playback_start_trace.dart';
import '../../../watch_together/widgets/watch_together_overlay.dart';
import '../../../watch_together/providers/watch_together_provider.dart';
import '../../app_bar_back_button.dart';
import '../../system_clock.dart';
import 'finish_time_builder.dart';

/// Header layout style for video controls
enum VideoHeaderStyle {
  /// Multi-line: Series name on first line, episode info on second line
  multiLine,

  /// Single-line: All info combined with separators (for macOS)
  singleLine,
}

/// Shared header widget for video controls with back button and title.
///
/// Displays the video title with optional series/episode information.
/// Supports both single-line (macOS) and multi-line (other platforms) layouts.
class VideoControlsHeader extends StatelessWidget {
  final MediaItem metadata;
  final VideoHeaderStyle style;

  /// Optional trailing widget (e.g., track/chapter controls)
  final Widget? trailing;

  /// Optional callback for back button. If null, defaults to Navigator.pop(true).
  final VoidCallback? onBack;
  final VoidCallback? onCancelAutoHide;
  final VoidCallback? onStartAutoHide;

  /// Whether to show the system clock. Off for a portrait phone, where the
  /// header is too narrow to fit the clock beside the title and trailing
  /// controls.
  final bool showClock;

  /// Custom fork: when given, the length is followed by when it will be over.
  final Player? player;

  static const _clockStyle = TextStyle(color: Colors.white70, fontSize: 14, fontWeight: .w500);

  const VideoControlsHeader({
    super.key,
    required this.metadata,
    this.style = VideoHeaderStyle.multiLine,
    this.trailing,
    this.onBack,
    this.onCancelAutoHide,
    this.onStartAutoHide,
    this.showClock = true,
    this.player,
  });

  @override
  Widget build(BuildContext context) {
    final itemTitle = metadata.title ?? t.common.unknown;
    return Row(
      children: [
        AppBarBackButton(style: BackButtonStyle.video, onPressed: onBack ?? () => Navigator.of(context).pop(true)),
        const SizedBox(width: 16),
        Expanded(
          child: style == VideoHeaderStyle.singleLine
              ? _buildSingleLineTitle(itemTitle)
              : _buildMultiLineTitle(itemTitle),
        ),
        Selector<WatchTogetherProvider, bool>(
          selector: (_, p) => p.isInSession,
          builder: (context, inSession, child) {
            if (!inSession) return const SizedBox.shrink();
            return Padding(
              padding: const EdgeInsets.only(right: 8),
              child: WatchTogetherSessionIndicator(
                onCancelAutoHide: onCancelAutoHide,
                onStartAutoHide: onStartAutoHide,
              ),
            );
          },
        ),
        if (showClock)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Row(
              mainAxisSize: .min,
              children: [
                // Custom fork: how long this video took to start.
                ListenableBuilder(
                  listenable: PlaybackStartTrace.instance,
                  builder: (context, _) {
                    final started = PlaybackStartTrace.instance.shortTotal;
                    return started == null ? const SizedBox.shrink() : Text('$started · ', style: _clockStyle);
                  },
                ),
                const SystemClock(style: _clockStyle),
              ],
            ),
          ),
        ?trailing,
      ],
    );
  }

  Widget _buildSingleLineTitle(String itemTitle) {
    final seriesName = metadata.grandparentTitle ?? itemTitle;
    final hasEpisodeInfo = metadata.parentIndex != null && metadata.index != null;

    final List<String> parts = [seriesName];

    if (hasEpisodeInfo) {
      parts.add('S${metadata.parentIndex}E${metadata.index}');
      parts.add(itemTitle);
    }

    return Text(
      toBulletedString(parts),
      style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: .w500),
      maxLines: 1,
      overflow: .ellipsis,
    );
  }

  Widget _buildMultiLineTitle(String itemTitle) {
    final List<String> secondLineParts = [];

    if (formatSeasonEpisodeLabel(metadata.parentIndex, metadata.index) case final episode?) {
      secondLineParts.add(episode);
      secondLineParts.add(itemTitle);
    }

    if (metadata.durationMs != null) {
      final length = formatDurationTextual(metadata.durationMs!);
      // Custom fork: "43 min", not "43Min".
      secondLineParts.add(
        length.replaceAllMapped(RegExp(r'(\d)(Std|Min)'), (m) => '${m[1]} ${m[2] == 'Min' ? 'min' : m[2]}'),
      );
    }

    return Column(
      crossAxisAlignment: .start,
      children: [
        Text(
          metadata.grandparentTitle ?? itemTitle,
          style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: .bold),
          maxLines: 1,
          overflow: .ellipsis,
        ),
        if (secondLineParts.isNotEmpty)
          if (player case final player? when metadata.durationMs != null)
            FinishTimeBuilder(
              player: player,
              builder: (context, finishTime) {
                final line = toBulletedString(secondLineParts);
                if (finishTime == null) return _secondLine(line);
                final clock = formatClockTime(finishTime, is24Hour: MediaQuery.alwaysUse24HourFormatOf(context));
                return _secondLine('$line (endet $clock)');
              },
            )
          else
            _secondLine(toBulletedString(secondLineParts)),
      ],
    );
  }

  Widget _secondLine(String text) => Text(
    text,
    style: const TextStyle(color: Colors.white70, fontSize: 14),
    maxLines: 1,
    overflow: .ellipsis,
  );
}
