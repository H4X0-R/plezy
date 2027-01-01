import 'dart:async';

import 'package:flutter/widgets.dart';

import '../media/media_item.dart';
import '../media/media_server_client.dart';
import '../services/found_backgrounds.dart';

/// Custom fork: hands [item] on with a background, also when none is chosen
/// for it on the server (see [FoundBackgrounds]). While one is looked up,
/// `searching` is true, so that the cover does not flash up before it.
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
  bool _searching = false;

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

  void _look() {
    final item = widget.item;
    _searching = false;
    if (item == null || widget.client == null || !FoundBackgrounds.isMissing(item)) return;
    _searching = !FoundBackgrounds.instance.isKnown(item, widget.client);
    unawaited(_find(item));
  }

  Future<void> _find(MediaItem item) async {
    final before = FoundBackgrounds.instance.pathOf(item);
    await FoundBackgrounds.instance.find(item, widget.client);
    if (!mounted || !identical(item, widget.item)) return;
    if (_searching || FoundBackgrounds.instance.pathOf(item) != before) setState(() => _searching = false);
  }

  @override
  Widget build(BuildContext context) {
    final item = widget.item;
    final path = item == null || widget.client == null ? null : FoundBackgrounds.instance.pathOf(item);
    return widget.builder(context, path == null ? item : item!.copyWith(artPath: path), _searching);
  }
}
