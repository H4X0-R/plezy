import 'dart:async';

import 'package:flutter/widgets.dart';

import '../media/media_item.dart';
import '../media/media_server_client.dart';
import '../services/found_backgrounds.dart';

/// Custom fork: hands [item] on with the background to show (see
/// [FoundBackgrounds]). While that is looked up, `searching` is true and the
/// item comes without one, so that neither the cover nor the background of
/// Plex flashes up before it. Plex's own is not held back for long.
class FoundBackgroundBuilder extends StatefulWidget {
  const FoundBackgroundBuilder({super.key, required this.item, required this.client, required this.builder});

  final MediaItem? item;

  /// Null when nothing may be looked up, e.g. offline.
  final MediaServerClient? client;
  final Widget Function(BuildContext context, MediaItem? item, bool searching) builder;

  @override
  State<FoundBackgroundBuilder> createState() => _FoundBackgroundBuilderState();
}

class _FoundBackgroundBuilderState extends State<FoundBackgroundBuilder> {
  static const _patience = Duration(milliseconds: 400);

  bool _searching = false;
  Timer? _impatient;

  @override
  void initState() {
    super.initState();
    _look();
  }

  @override
  void didUpdateWidget(covariant FoundBackgroundBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.item, widget.item) || !identical(oldWidget.client, widget.client)) _look();
  }

  @override
  void dispose() {
    _impatient?.cancel();
    super.dispose();
  }

  void _look() {
    _impatient?.cancel();
    final item = widget.item;
    _searching = false;
    if (item == null || widget.client == null) return;
    _searching = !FoundBackgrounds.instance.isKnown(item, widget.client);
    // Without a background of its own there is nothing better to show meanwhile.
    if (_searching && item.heroBackdropPaths.isNotEmpty) {
      _impatient = Timer(_patience, () => setState(() => _searching = false));
    }
    unawaited(_find(item));
  }

  Future<void> _find(MediaItem item) async {
    final before = FoundBackgrounds.instance.pathOf(item);
    await FoundBackgrounds.instance.find(item, widget.client);
    if (!mounted || !identical(item, widget.item)) return;
    _impatient?.cancel();
    if (_searching || FoundBackgrounds.instance.pathOf(item) != before) setState(() => _searching = false);
  }

  MediaItem? _shown() {
    final item = widget.item;
    if (item == null || widget.client == null) return item;
    if (!_searching) return FoundBackgrounds.instance.shown(item);
    return item.copyWith(
      artPath: '',
      backdropPaths: const [],
      grandparentArtPath: '',
      grandparentBackdropPaths: const [],
      backgroundSquarePath: '',
    );
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _shown(), _searching);
}
