import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';

import '../media/media_item.dart';
import '../media/media_kind.dart';
import '../media/media_server_client.dart';
import '../providers/offline_mode_provider.dart';
import '../services/cover_scores.dart';
import '../services/found_backgrounds.dart';
import '../utils/provider_extensions.dart';
import 'app_icon.dart';
import 'cover_pill.dart';

/// Custom fork: has the score of [item] looked up and builds again once it is
/// there. Null until then, and for what has none. The background of the title
/// is looked up along with it.
class CoverScoreBuilder extends StatefulWidget {
  const CoverScoreBuilder({super.key, required this.item, this.isOffline = false, required this.builder});

  final MediaItem item;
  final bool isOffline;
  final Widget Function(BuildContext context, CoverScore? score) builder;

  @override
  State<CoverScoreBuilder> createState() => _CoverScoreBuilderState();
}

class _CoverScoreBuilderState extends State<CoverScoreBuilder> {
  CoverScore? _score;

  @override
  void initState() {
    super.initState();
    CoverScores.instance.revision.addListener(_read);
    _score = _look();
    _prepareBackground();
  }

  @override
  void didUpdateWidget(covariant CoverScoreBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.item, widget.item) && oldWidget.isOffline == widget.isOffline) return;
    if (oldWidget.item.globalKey != widget.item.globalKey) {
      CoverScores.instance.gone(oldWidget.item, this);
      FoundBackgrounds.instance.gone(oldWidget.item);
    }
    _score = _look();
    _prepareBackground();
  }

  @override
  void dispose() {
    CoverScores.instance.revision.removeListener(_read);
    CoverScores.instance.gone(widget.item, this);
    FoundBackgrounds.instance.gone(widget.item);
    super.dispose();
  }

  MediaServerClient? get _client => context.getMediaClientForItemOrNull(widget.item, isOffline: widget.isOffline);

  CoverScore? _look() {
    CoverScores.instance.onMobileData = context.read<OfflineModeProvider?>()?.isCellularOnly ?? false;
    return CoverScores.instance.scoreOf(widget.item, _client, cover: this);
  }

  void _prepareBackground() => FoundBackgrounds.instance.prepare(widget.item, _client);

  void _read() {
    final score = _look();
    if (score != _score) setState(() => _score = score);
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _score);
}

/// Custom fork: the score at the top left of a cover, "★ 6.5" for a film, a
/// show, a season or an episode and "★ 4.2–7.8" for a collection. Goes into the
/// [Stack] of the cover.
class CoverScoreBadge extends StatelessWidget {
  const CoverScoreBadge({super.key, required this.item, this.isOffline = false, this.besides = 34});

  final MediaItem item;
  final bool isOffline;

  /// Left free for the watched mark at the top right.
  final double besides;

  static const _inset = 5.0;

  @override
  Widget build(BuildContext context) {
    final hasOne = switch (item.kind) {
      MediaKind.movie || MediaKind.show || MediaKind.season || MediaKind.episode || MediaKind.collection => true,
      _ => false,
    };
    if (!hasOne) return const SizedBox.shrink();
    return Positioned(
      top: _inset,
      left: _inset,
      right: besides,
      child: CoverScoreBuilder(
        item: item,
        isOffline: isOffline,
        builder: (context, score) => score == null
            ? const SizedBox.shrink()
            : Align(
                alignment: Alignment.topLeft,
                heightFactor: 1,
                child: FittedBox(fit: BoxFit.scaleDown, child: CoverScorePill(score: score)),
              ),
      ),
    );
  }
}

/// Custom fork: the star and the number of a [CoverScoreBadge] by themselves.
class CoverScorePill extends StatelessWidget {
  const CoverScorePill({super.key, required this.score, this.height = 22});

  final CoverScore score;
  final double height;

  @override
  Widget build(BuildContext context) => CoverPill(
    height: height,
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        const AppIcon(Symbols.star_rounded, fill: 1, color: CoverPill.yellow, size: 14),
        const SizedBox(width: 3),
        Text(
          score.label,
          maxLines: 1,
          softWrap: false,
          textScaler: TextScaler.noScaling,
          style: const TextStyle(color: CoverPill.yellow, fontSize: 12, height: 1.1, fontWeight: FontWeight.w700),
        ),
      ],
    ),
  );
}
