import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../focus/dpad_navigator.dart';
import '../media/media_item.dart';
import '../media/catalog_item_ref.dart';
import '../media/media_kind.dart';
import '../utils/platform_detector.dart';
import '../widgets/media_selection_bar.dart';

/// Custom fork: one ticked card, with the callbacks its list wired up.
class SelectedMedia {
  const SelectedMedia({
    required this.item,
    this.collectionId,
    this.isInContinueWatching = false,
    this.onRefresh,
    this.onListRefresh,
    this.onRemoveFromContinueWatching,
  });

  final MediaItem item;

  /// Set when the card is shown inside this collection.
  final String? collectionId;
  final bool isInContinueWatching;
  final void Function(MediaItem source)? onRefresh;
  final VoidCallback? onListRefresh;
  final VoidCallback? onRemoveFromContinueWatching;
}

/// Custom fork: multi-selection that replaces the long-press menu on phones
/// and desktop. A long press ticks a card, further taps tick more, and
/// [MediaSelectionBar] offers the actions over the app bar. The TV keeps its
/// menu, because a bar at the top is out of reach for the remote.
class MediaSelection extends ChangeNotifier with WidgetsBindingObserver {
  MediaSelection._();

  static final MediaSelection instance = MediaSelection._();

  final Map<String, SelectedMedia> _entries = {};
  OverlayState? _overlay;
  OverlayEntry? _bar;
  LocalHistoryEntry? _historyEntry;
  bool _busy = false;

  /// Call once before `runApp`, so system back reaches this observer before
  /// the app's navigators do.
  void attach(WidgetsBinding binding) {
    binding.addObserver(this);
    FocusManager.instance.addEarlyKeyEventHandler(_handleKey);
  }

  static bool supports(Object item, {required bool isOffline}) {
    if (isOffline || PlatformDetector.isTV() || item is! MediaItem) return false;
    if (item.isCatalogItem || item.serverId == null) return false;
    return switch (item.kind) {
      MediaKind.movie || MediaKind.show || MediaKind.season || MediaKind.episode || MediaKind.collection => true,
      _ => false,
    };
  }

  bool get isActive => _entries.isNotEmpty;
  List<SelectedMedia> get entries => List.unmodifiable(_entries.values);
  bool contains(MediaItem item) => _entries.containsKey(item.globalKey);

  /// An action is running; the bar hides so it does not cover dialogs.
  bool get isBusy => _busy;
  set isBusy(bool value) {
    if (_busy == value) return;
    _busy = value;
    notifyListeners();
  }

  /// Ticks or unticks a card. [context] is the card's; the first tick puts the
  /// bar on that card's navigator.
  void toggle(BuildContext context, SelectedMedia entry) {
    if (_busy) return;
    final key = entry.item.globalKey;
    if (_entries.containsKey(key)) {
      if (_entries.length == 1) {
        clear();
        return;
      }
      _entries.remove(key);
      notifyListeners();
      return;
    }
    final isFirst = _entries.isEmpty;
    _entries[key] = entry;
    if (isFirst) _open(context);
    notifyListeners();
  }

  void _open(BuildContext context) {
    final overlay = Navigator.of(context).overlay;
    if (overlay == null) return;
    // Keeps a back gesture from closing the page while something is ticked.
    final historyEntry = LocalHistoryEntry(
      impliesAppBarDismissal: false,
      onRemove: () {
        _historyEntry = null;
        clear();
      },
    );
    _historyEntry = historyEntry;
    ModalRoute.of(context)?.addLocalHistoryEntry(historyEntry);

    final bar = OverlayEntry(builder: (_) => const MediaSelectionBar());
    _overlay = overlay;
    _bar = bar;
    overlay.insert(bar);
  }

  void clear() {
    if (_entries.isEmpty && _bar == null) return;
    _entries.clear();
    _busy = false;

    final historyEntry = _historyEntry;
    _historyEntry = null;
    historyEntry?.remove();

    final bar = _bar;
    _bar = null;
    if (bar != null && (_overlay?.mounted ?? false)) bar.remove();
    _overlay = null;
    notifyListeners();
  }

  /// Closes an open panel that is not a route (server tasks on the phone).
  /// Lives here because only this observer sees system back before the
  /// navigators do.
  VoidCallback? dismissOpenPanel;

  @override
  Future<bool> didPopRoute() async {
    if (dismissOpenPanel case final dismiss?) {
      dismiss();
      return true;
    }
    if (!isActive || _busy) return false;
    clear();
    return true;
  }

  KeyEventResult _handleKey(KeyEvent event) {
    if (!isActive || _busy || !event.logicalKey.isBackKey) return KeyEventResult.ignored;
    if (event is KeyUpEvent) clear();
    return KeyEventResult.handled;
  }
}
