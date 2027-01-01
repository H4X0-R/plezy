import 'dart:async';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';

import '../exceptions/media_server_exceptions.dart';
import '../i18n/strings.g.dart';
import '../media/ids.dart';
import '../media/media_backend.dart';
import '../media/media_item.dart';
import '../media/media_item_labels.dart';
import '../media/media_kind.dart';
import '../media/media_server_client.dart';
import '../metadata_edit/metadata_edit_adapters.dart';
import '../profiles/active_profile_provider.dart';
import '../providers/download_provider.dart';
import '../providers/multi_server_provider.dart';
import '../providers/watch_state_store.dart';
import '../screens/metadata_edit_screen.dart';
import '../services/media_selection.dart';
import '../services/watch_actions.dart';
import '../services/recent_collections.dart';
import '../utils/app_logger.dart';
import '../utils/custom_fork.dart';
import '../utils/delete_impact.dart';
import '../utils/deletion_notifier.dart';
import '../utils/dialogs.dart';
import '../utils/download_utils.dart';
import '../utils/error_message_utils.dart';
import '../utils/library_refresh_notifier.dart';
import '../utils/provider_extensions.dart';
import '../utils/snackbar_helper.dart';
import 'app_icon.dart';
import 'app_menu.dart';
import 'collection_picker_dialog.dart';
import 'media_context_menu.dart';

/// Custom fork: the action bar over the app bar while cards are ticked.
/// Lives in an [OverlayEntry] owned by [MediaSelection].
class MediaSelectionBar extends StatefulWidget {
  const MediaSelectionBar({super.key});

  @override
  State<MediaSelectionBar> createState() => _MediaSelectionBarState();
}

class _MediaSelectionBarState extends State<MediaSelectionBar> {
  final _selection = MediaSelection.instance;

  @override
  void dispose() {
    // The navigator went away (profile switch): drop what was ticked there.
    scheduleMicrotask(() {
      if (_selection.isActive) _selection.clear();
    });
    super.dispose();
  }

  List<MediaItem> get _items => [for (final entry in _selection.entries) context.readFreshWatchState(entry.item)];

  MediaServerClient? _clientFor(MediaItem item) => context.tryGetMediaClientForServer(serverIdOrNull(item.serverId));

  bool _isAdminFor(MediaItem item) {
    final serverId = serverIdOrNull(item.serverId);
    if (serverId == null) return false;
    return isAdminActionAllowedForMediaItem(
      isOwnerOrAdmin: context.read<MultiServerProvider>().serverManager.isOwnerOrAdmin(serverId),
      itemBackend: item.backend,
      activeProfile: context.read<ActiveProfileProvider>().active,
    );
  }

  /// Plex lets only the owner delete. Other servers decide per item, which
  /// they report when the delete is sent.
  bool _mayDelete(MediaItem item) =>
      _isAdminFor(item) || (item.backend != MediaBackend.plex && item.kind != MediaKind.collection);

  /// Runs [action] with the bar hidden. The selection ends when it returns
  /// true and stays when the user backed out.
  Future<void> _run(Future<bool> Function() action) async {
    if (_selection.isBusy) return;
    _selection.isBusy = true;
    var done = false;
    try {
      done = await action();
    } catch (e, st) {
      appLogger.e('Selection action failed', error: e, stackTrace: st);
      if (mounted) showErrorSnackBar(context, t.messages.errorLoading(error: localizedErrorReason(e)));
    } finally {
      _selection.isBusy = false;
      if (done) _selection.clear();
    }
  }

  /// Shows a spinner while [work] runs.
  Future<T> _withSpinner<T>(Future<T> Function() work) async {
    final spinner = ScopedLoadingDialogController();
    spinner.show(
      context,
      builder: (_) => const PopScope(canPop: false, child: Center(child: CircularProgressIndicator())),
    );
    try {
      return await work();
    } finally {
      await spinner.dismiss();
    }
  }

  void _refreshItems(List<SelectedMedia> entries) {
    for (final entry in entries) {
      entry.onRefresh?.call(entry.item);
    }
  }

  void _refreshLists(List<SelectedMedia> entries) {
    for (final refresh in {for (final entry in entries) ?entry.onListRefresh}) {
      refresh();
    }
  }

  void _report({required int ok, required int failed, required String success}) {
    if (!mounted) return;
    if (failed == 0) {
      showSuccessSnackBar(context, success);
    } else {
      showErrorSnackBar(context, ok == 0 ? 'Hat nicht geklappt' : '$ok geklappt, $failed fehlgeschlagen');
    }
  }

  Future<bool> _setWatched({required bool watched}) async {
    final entries = _selection.entries;
    final items = _items;
    var failed = 0;
    await _withSpinner(() async {
      for (final item in items) {
        if (!mounted) return;
        try {
          final outcome = await WatchActions.setWatched(context, item, watched: watched);
          if (outcome == WatchMarkOutcome.skipped) failed++;
        } catch (e) {
          appLogger.w('Could not mark ${item.id}', error: e);
          failed++;
        }
      }
    });
    _report(
      ok: items.length - failed,
      failed: failed,
      success: watched ? t.messages.markedAsWatched : t.messages.markedAsUnwatched,
    );
    _refreshItems(entries);
    return true;
  }

  Future<String?> _libraryIdOf(MediaItem item, MediaServerClient client) async {
    final own = item.libraryId;
    if (own != null && own.isNotEmpty) return own;
    final details = await client.fetchItem(item.id);
    final fetched = details?.libraryId;
    if (fetched != null && fetched.isNotEmpty) return fetched;
    final showId = item.grandparentId;
    return showId == null ? null : (await client.fetchItem(showId))?.libraryId;
  }

  Future<bool> _addToCollection() async {
    final items = _items;
    final first = items.first;
    final client = _clientFor(first);
    if (client == null) {
      showErrorSnackBar(context, t.errors.reasonUnreachable);
      return false;
    }
    const mixed = 'In eine Sammlung passen nur Titel derselben Art aus einer Mediathek';
    if (items.any((item) => item.serverId != first.serverId || item.kind != first.kind)) {
      showErrorSnackBar(context, mixed);
      return false;
    }
    final libraryIds = await _withSpinner(() async => {for (final item in items) await _libraryIdOf(item, client)});
    if (!mounted) return false;
    final libraryId = libraryIds.first;
    if (libraryIds.length > 1) {
      showErrorSnackBar(context, mixed);
      return false;
    }
    if (libraryId == null || libraryId.isEmpty) {
      showErrorSnackBar(context, t.messages.unableToDetermineLibrarySection);
      return false;
    }

    final recent = RecentCollections(
      profileId: context.read<ActiveProfileProvider>().activeId,
      serverId: first.serverId,
      libraryId: libraryId,
    );
    final picked = await showScopedDialog<String>(
      context: context,
      builder: (_) => CollectionSelectionDialog(client: client, recent: recent),
    );
    if (picked == null || !mounted) return false;

    String? collectionId;
    if (picked == '_create_new') {
      final name = await showTextInputDialog(
        context,
        title: t.common.createNew,
        labelText: t.collections.collectionName,
        hintText: t.collections.enterCollectionName,
      );
      if (name == null || name.isEmpty || !mounted) return false;
      collectionId = await _withSpinner(
        () => client.createCollection(libraryId: libraryId, title: name, items: items, itemKind: first.kind),
      );
    } else {
      final added = await _withSpinner(() => client.addToCollection(collectionId: picked, items: items));
      if (added) collectionId = picked;
    }
    if (collectionId != null) await recent.used(collectionId);
    if (!mounted) return false;
    if (collectionId == null) {
      showErrorSnackBar(context, t.collections.errorAddingToCollection);
      return false;
    }
    showSuccessSnackBar(context, picked == '_create_new' ? t.collections.created : t.collections.addedToCollection);
    LibraryRefreshNotifier().notifyCollectionsChanged();
    MediaContextMenuState.triggerEagerSyncIfRuleExists(context, client.serverId, collectionId);
    return true;
  }

  Future<bool> _removeFromCollection() async {
    final entries = _selection.entries;
    final confirmed = await showDeleteConfirmation(
      context,
      title: t.collections.removeFromCollection,
      message: entries.length == 1
          ? t.collections.removeFromCollectionConfirm(title: entries.first.item.displayTitle)
          : '${entries.length} Titel aus der Sammlung entfernen? Die Titel selbst bleiben erhalten.',
      confirmText: 'Entfernen',
    );
    if (!confirmed || !mounted) return false;
    var failed = 0;
    await _withSpinner(() async {
      for (final entry in entries) {
        if (!mounted) return;
        final client = _clientFor(entry.item);
        try {
          final ok =
              client != null &&
              await client.removeFromCollection(collectionId: entry.collectionId!, item: entry.item);
          if (!ok) failed++;
        } catch (e) {
          appLogger.w('Could not remove ${entry.item.id} from collection', error: e);
          failed++;
        }
      }
    });
    _report(ok: entries.length - failed, failed: failed, success: t.collections.removedFromCollection);
    LibraryRefreshNotifier().notifyCollectionsChanged();
    _refreshLists(entries);
    return true;
  }

  Future<bool> _removeFromContinueWatching() async {
    final entries = _selection.entries;
    var failed = 0;
    await _withSpinner(() async {
      for (final entry in entries) {
        if (!mounted) return;
        try {
          await WatchActions.removeFromContinueWatching(context, entry.item);
        } catch (e) {
          appLogger.w('Could not remove ${entry.item.id} from continue watching', error: e);
          failed++;
        }
      }
    });
    _report(ok: entries.length - failed, failed: failed, success: t.messages.removedFromContinueWatching);
    for (final refresh in {for (final entry in entries) ?entry.onRemoveFromContinueWatching}) {
      refresh();
    }
    return true;
  }

  Future<bool> _delete() async {
    final entries = _selection.entries;
    final items = [for (final entry in entries) entry.item];
    final areCollections = items.first.kind == MediaKind.collection;

    // What the server will really destroy: one file can back several titles.
    final siblings = <String, MediaItem>{};
    var unverified = 0;
    if (!areCollections) {
      await _withSpinner(() async {
        for (final item in items) {
          if (!mounted) return;
          if (item.kind != MediaKind.movie && item.kind != MediaKind.episode) continue;
          final client = _clientFor(item);
          if (client == null) continue;
          final impact = await resolveDeleteImpact(item: item, client: client);
          if (impact.isUnverified) unverified++;
          for (final sibling in impact.sharedWith) {
            if (!items.any((other) => other.globalKey == sibling.globalKey)) siblings[sibling.globalKey] = sibling;
          }
        }
      });
      if (!mounted) return false;
    }

    const shown = 10;
    final names = [
      for (final item in items.take(shown)) '• ${formatMediaTargetLabel(item)}',
      if (items.length > shown) '… und ${items.length - shown} weitere',
    ].join('\n');
    final warnings = [
      areCollections
          ? 'Nur die Sammlung verschwindet, die Titel darin bleiben erhalten.'
          : 'Die Dateien werden dauerhaft vom Server gelöscht.',
      if (items.any((item) => item.kind == MediaKind.show || item.kind == MediaKind.season))
        'Bei Serien und Staffeln werden alle Folgen darin gelöscht.',
      if (siblings.isNotEmpty) ...[
        'Diese Titel liegen in denselben Dateien und werden mitgelöscht:',
        for (final sibling in siblings.values) '• ${formatMediaTargetLabel(sibling)}',
      ],
      if (unverified > 0) 'Bei $unverified Titel(n) ließ sich nicht prüfen, welche Dateien betroffen sind.',
    ].join('\n');
    final what = areCollections ? 'Sammlung' : 'Titel';
    final whatPlural = areCollections ? 'Sammlungen' : 'Titel';
    final confirmed = await showDeleteConfirmation(
      context,
      title: items.length == 1 ? '$what löschen?' : '${items.length} $whatPlural löschen?',
      message: names,
      warning: warnings,
    );
    if (!confirmed || !mounted) return false;

    final deleted = <String>{};
    var failed = 0;
    var refused = false;
    await _withSpinner(() async {
      for (final item in items) {
        if (!mounted) return;
        final client = _clientFor(item);
        try {
          final ok =
              client != null &&
              (areCollections ? await client.deleteCollection(item) : await client.deleteMediaItem(item));
          if (!ok) {
            failed++;
            continue;
          }
          deleted.add(item.globalKey);
          if (!areCollections) DeletionNotifier().notifyDeletedItem(item: item);
        } on MediaDeletionRefusedException catch (e) {
          appLogger.w('Media deletion refused by server setting', error: e);
          failed++;
          refused = true;
          return;
        } catch (e) {
          appLogger.e('Could not delete ${item.id}', error: e);
          failed++;
        }
      }
    });
    if (deleted.isNotEmpty) {
      for (final sibling in siblings.values) {
        DeletionNotifier().notifyDeletedItem(item: sibling);
      }
    }
    if (refused && mounted) {
      showErrorSnackBar(context, t.mediaMenu.mediaDeletionDisabledOnServer);
    } else {
      _report(
        ok: deleted.length,
        failed: failed,
        success: areCollections ? t.collections.deleted : t.mediaMenu.mediaDeletedSuccessfully,
      );
    }
    if (areCollections) LibraryRefreshNotifier().notifyCollectionsChanged();
    if (deleted.isNotEmpty) _refreshLists(entries);
    return true;
  }

  Future<bool> _edit({bool artwork = false}) async {
    final entry = _selection.entries.single;
    final navigator = Navigator.of(context);
    await navigator.push(
      MaterialPageRoute<void>(builder: (_) => MetadataEditScreen(metadata: entry.item, artwork: artwork)),
    );
    if (entry.item.kind == MediaKind.collection) {
      // Labels decide which collections are sub-collections.
      LibraryRefreshNotifier().notifyCollectionsChanged();
      if (entry.onListRefresh case final refresh?) {
        refresh();
        return true;
      }
    }
    entry.onRefresh?.call(entry.item);
    return true;
  }

  Future<bool> _download() async {
    final item = _items.single;
    final client = _clientFor(item);
    if (client == null) return false;
    await queueDownloadWithFeedback(
      context,
      metadata: item,
      client: client,
      downloadProvider: context.read<DownloadProvider>(),
    );
    return true;
  }

  Future<bool> _showMore(List<AppMenuItem<String>> entries, BuildContext buttonContext) async {
    final box = buttonContext.findRenderObject() as RenderBox?;
    final picked = await showAdaptiveAppMenu<String>(
      context,
      entries: entries,
      position: box?.localToGlobal(box.size.bottomRight(Offset.zero)),
      isScrollControlled: true,
    );
    if (!mounted) return false;
    return switch (picked) {
      'edit_artwork' => await _edit(artwork: true),
      'download' => await _download(),
      'remove_from_collection' => await _removeFromCollection(),
      'remove_from_continue_watching' => await _removeFromContinueWatching(),
      'delete' => await _delete(),
      _ => false,
    };
  }

  Widget _button(IconData icon, String tooltip, Future<bool> Function() action) => IconButton(
    icon: AppIcon(icon, fill: 1),
    tooltip: tooltip,
    onPressed: () => unawaited(_run(action)),
  );

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _selection,
      builder: (context, _) {
        if (!_selection.isActive || _selection.isBusy) return const SizedBox.shrink();
        final entries = _selection.entries;
        final items = _items;
        final colorScheme = Theme.of(context).colorScheme;
        final collections = items.where((item) => item.kind == MediaKind.collection).length;
        final onlyTitles = collections == 0;
        final onlyCollections = collections == items.length;
        final allWatched = items.every((item) => item.isWatched);
        final canEdit =
            items.length == 1 &&
            _isAdminFor(items.single) &&
            supportsMetadataEdit(_clientFor(items.single), items.single.kind);
        final canDelete = serverDeletionEnabled && (onlyTitles || onlyCollections) && items.every(_mayDelete);
        final canManageCollections = items.every((item) => item.backend == MediaBackend.plex || _isAdminFor(item));

        final more = <AppMenuItem<String>>[
          if (canEdit)
            AppMenuItem(value: 'edit_artwork', icon: Symbols.image_rounded, label: t.metadataEdit.artwork),
          if (onlyTitles && items.length == 1 && downloadsAvailable)
            AppMenuItem(value: 'download', icon: Symbols.download_rounded, label: t.downloads.downloadNow),
          if (onlyTitles && canManageCollections && entries.every((entry) => entry.collectionId != null))
            AppMenuItem(
              value: 'remove_from_collection',
              icon: Symbols.delete_outline_rounded,
              label: t.collections.removeFromCollection,
            ),
          if (entries.every((entry) => entry.isInContinueWatching) &&
              items.every((item) => _clientFor(item)?.capabilities.continueWatchingRemoval ?? false))
            AppMenuItem(
              value: 'remove_from_continue_watching',
              icon: Symbols.close_rounded,
              label: t.mediaMenu.removeFromContinueWatching,
            ),
          if (canDelete)
            AppMenuItem(
              value: 'delete',
              icon: Symbols.delete_rounded,
              label: onlyCollections ? t.collections.deleteCollection : t.common.delete,
              destructive: true,
            ),
        ];

        return Align(
          alignment: Alignment.topCenter,
          child: Material(
            color: colorScheme.surfaceContainerHigh,
            elevation: 4,
            child: SafeArea(
              bottom: false,
              child: SizedBox(
                height: kToolbarHeight,
                child: Row(
                  children: [
                    IconButton(
                      icon: const AppIcon(Symbols.close_rounded, fill: 1),
                      tooltip: 'Auswahl beenden',
                      onPressed: _selection.clear,
                    ),
                    Expanded(
                      child: Text(
                        '${items.length} ausgewählt',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                    if (onlyTitles)
                      allWatched
                          ? _button(
                              Symbols.remove_circle_outline_rounded,
                              t.mediaMenu.markAsUnwatched,
                              () => _setWatched(watched: false),
                            )
                          : _button(
                              Symbols.check_circle_outline_rounded,
                              t.mediaMenu.markAsWatched,
                              () => _setWatched(watched: true),
                            ),
                    if (onlyTitles && canManageCollections)
                      _button(Symbols.collections_rounded, 'Zur Sammlung hinzufügen', _addToCollection),
                    if (canEdit) _button(Symbols.edit_rounded, t.metadataEdit.editMetadata, _edit),
                    if (more.isNotEmpty)
                      Builder(
                        builder: (buttonContext) => IconButton(
                          icon: const AppIcon(Symbols.more_vert_rounded, fill: 1),
                          tooltip: 'Mehr',
                          onPressed: () => unawaited(_run(() => _showMore(more, buttonContext))),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Custom fork: tick mark on a card while [MediaSelection] is active. Covers
/// the whole card, so title links inside it do not open while ticking.
class SelectableMediaOverlay extends StatelessWidget {
  const SelectableMediaOverlay({super.key, required this.item, required this.onToggle, required this.child});

  final MediaItem item;
  final VoidCallback onToggle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final selection = MediaSelection.instance;
    return ListenableBuilder(
      listenable: selection,
      child: child,
      builder: (context, child) {
        final colorScheme = Theme.of(context).colorScheme;
        final selected = selection.isActive && selection.contains(item);
        return Stack(
          fit: StackFit.passthrough,
          clipBehavior: Clip.none,
          children: [
            child!,
            if (selection.isActive)
              Positioned.fill(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: onToggle,
                  onLongPress: onToggle,
                  onSecondaryTap: onToggle,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: selected ? colorScheme.primary.withValues(alpha: 0.28) : null,
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: Padding(
                        padding: const EdgeInsets.all(8),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            shape: BoxShape.circle,
                            color: selected ? colorScheme.primary : Colors.black.withValues(alpha: 0.45),
                            border: Border.all(color: Colors.white, width: 2),
                          ),
                          child: SizedBox.square(
                            dimension: 26,
                            child: selected
                                ? Center(
                                    child: AppIcon(
                                      Symbols.check_rounded,
                                      fill: 1,
                                      size: 18,
                                      color: colorScheme.onPrimary,
                                    ),
                                  )
                                : null,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
