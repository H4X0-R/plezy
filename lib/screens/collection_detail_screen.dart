import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';
import '../media/ids.dart';
import '../focus/focusable_action_bar.dart';
import '../media/library_query.dart';
import '../media/media_item.dart';
import '../mixins/deletion_aware.dart';
import '../mixins/paginated_item_loader.dart';
import '../mixins/standard_paginated_view.dart';
import '../services/device_performance.dart';
import '../providers/download_provider.dart';
import '../theme/mono_tokens.dart';
import '../utils/app_logger.dart';
import '../utils/content_utils.dart';
import '../utils/deletion_notifier.dart';
import '../utils/error_message_utils.dart';
import '../utils/download_utils.dart';
import '../utils/downloads_folder_actions.dart';
import '../utils/desktop_window_padding.dart';
import '../utils/layout_constants.dart';
import '../utils/media_image_helper.dart';
import '../utils/media_server_http_client.dart';
import '../utils/platform_detector.dart';
import '../utils/snackbar_helper.dart';
import '../widgets/app_bar_back_button.dart';
import '../widgets/collapsible_text.dart';
import '../widgets/cycling_media_backdrop.dart';
import '../widgets/optimized_media_image.dart';
import '../widgets/rasterized_gradient.dart';
import '../widgets/refresh_spin.dart';
import '../widgets/side_navigation_rail.dart';
import '../i18n/strings.g.dart';
import 'base_media_list_detail_screen.dart';
import 'focusable_detail_screen_mixin.dart';
import '../mixins/grid_focus_node_mixin.dart';
import '../services/playlist_items_loader.dart';
import '../metadata_edit/metadata_edit_adapters.dart';
import 'metadata_edit_screen.dart';
import '../media/media_kind.dart';
import '../services/sub_collections.dart';
import '../services/custom_updater.dart';
import '../services/content_changes.dart';
import '../navigation/profile_navigation_scope.dart';

/// Screen to display the contents of a collection.
///
/// Header follows the album/artist detail pages: the collection poster beside
/// its title, item count, year span and summary, with the Play / Shuffle /
/// Download row underneath. The collection's backdrop art washes the
/// header region and fades into the scaffold background before the grid.
class CollectionDetailScreen extends StatefulWidget {
  final MediaItem collection;

  /// Offline mode: the downloads folder of [collection]. Lists its downloaded
  /// titles from [DownloadProvider] and offers marking and deleting those
  /// downloads in place of the server collection's actions.
  final bool isOffline;

  const CollectionDetailScreen({super.key, required this.collection, this.isOffline = false});

  @override
  State<CollectionDetailScreen> createState() => _CollectionDetailScreenState();
}

class _CollectionDetailScreenState extends BaseMediaListDetailScreen<CollectionDetailScreen>
    with
        GridFocusNodeMixin<CollectionDetailScreen>,
        FocusableDetailScreenMixin<CollectionDetailScreen>,
        PaginatedItemLoader<MediaItem, CollectionDetailScreen>,
        PaginatedItemUpdatable<CollectionDetailScreen>,
        StandardPaginatedView<MediaItem, CollectionDetailScreen>,
        DeletionAware<CollectionDetailScreen>,
        RouteAware {
  static const int _pageSize = 200;

  /// Scroll offset where the pinned title starts fading in, and the distance
  /// over which it completes. Roughly where the poster leaves the viewport.
  static const double _titleFadeStart = 120;
  static const double _titleFadeDistance = 80;

  final FocusNode _summaryFocusNode = FocusNode(debugLabel: 'collection_summary');
  final FocusNode _backFocusNode = FocusNode(debugLabel: 'collection_back');

  /// Collections labelled `parent:<this collection's title>`, shown as their
  /// own section above the items. See [SubCollectionIndex].
  List<MediaItem> _subCollections = const [];

  /// Contents of same-named collections in other libraries (e.g. the shows of
  /// a "Marvel" collection in TV Shows), one section per library.
  List<_RelatedSection> _relatedSections = const [];

  /// Whether this collection sits in a show library; decides section order.
  bool _inShowLibrary = false;

  /// Sub-collections of those same-named collections; listed together with
  /// this collection's own sub-collections.
  List<MediaItem> _relatedSubCollections = const [];

  /// Title of this collection's library ("Filme", "Serien", …) when the
  /// collection row did not carry it.
  String? _resolvedLibraryTitle;

  /// This collection as last read from the server; the widget's copy is the
  /// state from when the page was opened.
  MediaItem? _freshCollection;
  MediaItem get _collection => _freshCollection ?? widget.collection;

  RouteObserver<PageRoute<dynamic>>? _routeObserver;
  PageRoute<dynamic>? _route;

  @override
  void initState() {
    super.initState();
    ContentChanges.instance.addListener(_reloadQuietly);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final routeObserver = ProfileNavigationScope.of(context).routeObserver;
    final route = ModalRoute.of(context);
    if (route is! PageRoute<dynamic>) return;
    if (route == _route && routeObserver == _routeObserver) return;
    _routeObserver?.unsubscribe(this);
    _route = route;
    _routeObserver = routeObserver;
    routeObserver.subscribe(this, route);
  }

  @override
  void didPopNext() => _reloadQuietly();

  /// Custom fork: turns the refresh icon.
  final RefreshSpin _refreshSpin = RefreshSpin();

  /// Custom fork: refetch everything while the current content stays visible.
  Future<void> _reloadQuietly() async {
    if (!mounted || widget.isOffline || isLoading) return;
    try {
      final fresh = await mediaClient.fetchItem(widget.collection.id);
      if (!mounted) return;
      if (fresh != null) setState(() => _freshCollection = fresh);
    } catch (e) {
      appLogger.d('Could not refresh collection details', error: e);
      if (!mounted) return;
    }
    if (isLoading) return;
    if (loadedItems.isEmpty) return loadItems();
    _filteredItems = null;
    _subInfoFuture = _loadSubCollections();
    final result = await repopulateLoadedRange(idOf: (item) => item.id);
    if (!mounted || result == null) return;
    setState(() => items = loadedItems.values.toList());
  }

  @override
  MediaItem get mediaItem => _collection;

  @override
  String get title => _collection.title!;

  @override
  String get emptyMessage => t.collections.empty;

  @override
  bool get hasItems =>
      totalSize > 0 || _subCollections.isNotEmpty || _relatedSubCollections.isNotEmpty || _relatedSections.isNotEmpty;

  /// Sub-collection info for the current load; [fetchPage] waits for it so
  /// sub-collection members can be left out of "Alle".
  Future<_SubCollectionInfo>? _subInfoFuture;

  /// "Alle" without sub-collection members, read once per load.
  List<MediaItem>? _filteredItems;

  bool get _isMusic {
    final loaded = loadedItems.values;
    return loaded.isNotEmpty && loaded.every((item) => item.kind.isMusic);
  }

  /// Offline, follow deletions of the listed titles (a member card's own
  /// "Delete download", say) so the grid never offers a vanished download.
  @override
  Set<String>? get deletionGlobalKeys =>
      widget.isOffline ? {for (final item in loadedItems.values) item.globalKey} : null;

  @override
  Set<String>? get deletionIds => widget.isOffline ? null : const {};

  @override
  void onDeletionEvent(DeletionEvent event) {
    // Online, [ContentChanges] reloads the page in place.
    if (widget.isOffline) loadItems();
  }

  @override
  void dispose() {
    _refreshSpin.dispose();
    ContentChanges.instance.removeListener(_reloadQuietly);
    _routeObserver?.unsubscribe(this);
    disposePagination();
    disposeFocusResources();
    _summaryFocusNode.dispose();
    _backFocusNode.dispose();
    super.dispose();
  }

  @override
  Future<LibraryPage<MediaItem>> fetchPage(int start, int size, AbortController? abort) async {
    if (widget.isOffline) {
      final items = context.read<DownloadProvider>().downloadedCollectionItems(_collection.globalKey);
      return LibraryPage(items: items.skip(start).take(size).toList(), totalCount: items.length, offset: start);
    }
    final info = await (_subInfoFuture ?? Future.value(_SubCollectionInfo.empty));
    if (info.members.isEmpty) {
      return mediaClient.fetchCollectionPage(
        _collection.id,
        start: start,
        size: size,
        abort: abort,
        libraryId: _collection.libraryId,
        libraryTitle: _collection.libraryTitle,
      );
    }
    final all = _filteredItems ??= await _loadItemsWithoutSubMembers(info);
    return LibraryPage(items: all.skip(start).take(size).toList(), totalCount: all.length, offset: start);
  }

  /// Every item of this collection except those that sit in one of its
  /// sub-collections; those are reached through the sub-collection instead.
  Future<List<MediaItem>> _loadItemsWithoutSubMembers(_SubCollectionInfo info) async {
    final page = await mediaClient.fetchCollectionPage(
      _collection.id,
      libraryId: _collection.libraryId,
      libraryTitle: _collection.libraryTitle,
    );
    return [
      for (final item in page.items)
        if (!info.members.containsKey(item.id)) item,
    ];
  }

  @override
  List<Widget> buildStateSlivers() {
    // A collection whose own items all sit in sub-collections is not empty.
    if (totalSize == 0 && !isLoading && errorMessage == null && hasItems) return const [];
    return super.buildStateSlivers();
  }

  @override
  Future<void> loadItems() {
    _filteredItems = null;
    _subInfoFuture = _loadSubCollections();
    return loadStandardPaginatedItems(
      pageSize: _pageSize,
      errorMessageFor: (error, stackTrace) =>
          localizedLoadErrorMessage(error, stackTrace, context: t.collections.collection),
      onLoaded: (loadedCount, totalCount) {
        appLogger.d('Loaded $loadedCount of $totalCount items for collection: ${_collection.title}');
        autoFocusFirstItemAfterLoad();
      },
    );
  }

  Future<_SubCollectionInfo> _loadSubCollections() async {
    if (widget.isOffline) return _SubCollectionInfo.empty;
    try {
      // Rows from some lists (e.g. the library grid) omit the library id;
      // the collection's own details always carry it.
      var libraryId = _collection.libraryId;
      if (libraryId == null || _collection.libraryTitle == null) {
        final details = await mediaClient.fetchItem(_collection.id);
        libraryId ??= details?.libraryId;
        final title = details?.libraryTitle;
        if (title != null && _collection.libraryTitle == null && mounted) {
          setState(() => _resolvedLibraryTitle = title);
        }
      }
      if (libraryId == null) {
        appLogger.w('Sub-collections: no library id for ${_collection.title}');
        return _SubCollectionInfo.empty;
      }
      // Short reuse window so freshly edited labels show up when the
      // collection is reopened.
      _loadRelatedSections(libraryId);
      final (index, _) = await (
        SubCollectionIndex.forLibrary(mediaClient, libraryId, maxAge: const Duration(seconds: 30)),
        SubCollectionIndex.preloadTitleCounts(mediaClient),
      ).wait;
      final subs = index.childrenOf(_collection);
      final members = <String, MediaItem>{};
      for (final sub in subs) {
        final page = await mediaClient.fetchCollectionPage(
          sub.id,
          libraryId: libraryId,
          libraryTitle: _collection.libraryTitle,
        );
        for (final item in page.items) {
          members[item.id] = item;
        }
      }
      if (mounted) setState(() => _subCollections = subs);
      return _SubCollectionInfo(members);
    } catch (e) {
      appLogger.w('Could not load sub-collections for ${_collection.title}', error: e);
      return _SubCollectionInfo.empty;
    }
  }

  Future<void> _loadRelatedSections(String libraryId) async {
    try {
      final client = mediaClient;
      final libraries = await client.fetchLibraries();
      final inShowLibrary = libraries.any((l) => l.id == libraryId && l.kind == MediaKind.show);
      if (mounted && inShowLibrary != _inShowLibrary) setState(() => _inShowLibrary = inShowLibrary);
      final matches = await SubCollectionIndex.sameNamedInOtherLibraries(client, _collection, libraryId);
      final sections = <_RelatedSection>[];
      final relatedSubs = <MediaItem>[];
      for (final match in matches) {
        // Sub-collections of the same-named collection, and their members,
        // which are then left out of that library's section.
        final members = <String>{};
        try {
          final index = await SubCollectionIndex.forLibrary(
            client,
            match.library.id,
            maxAge: const Duration(seconds: 30),
          );
          for (final sub in index.childrenOf(match.collection)) {
            relatedSubs.add(sub);
            final subPage = await client.fetchCollectionPage(
              sub.id,
              libraryId: match.library.id,
              libraryTitle: match.library.title,
            );
            members.addAll(subPage.items.map((item) => item.id));
          }
        } catch (e) {
          appLogger.w('Could not load sub-collections of ${match.library.title}', error: e);
        }

        final page = await client.fetchCollectionPage(
          match.collection.id,
          libraryId: match.library.id,
          libraryTitle: match.library.title,
        );
        final items = [
          for (final item in page.items)
            if (!members.contains(item.id)) item,
        ];
        if (items.isEmpty) continue;
        sections.add((
          title: match.library.title,
          collectionId: match.collection.id,
          isShow: match.library.kind == MediaKind.show,
          items: items,
        ));
      }
      if (!mounted) return;
      setState(() {
        _relatedSections = sections;
        _relatedSubCollections = relatedSubs;
      });
    } catch (e) {
      appLogger.w('Could not load same-named collections for ${_collection.title}', error: e);
    }
  }

  /// The sections below the items, in the order they are shown.
  List<_ExtraSection> _extraSections(List<MediaItem> subs) {
    if (widget.isOffline) return const [];
    List<_ExtraSection> related({required bool shows}) => [
      for (final section in _relatedSections)
        if (section.isShow == shows && section.items.isNotEmpty)
          (title: section.title, collectionId: section.collectionId, items: section.items),
    ];
    final own = [if (subs.isNotEmpty) (title: t.collections.title, collectionId: null, items: subs)];
    // Movie library: Filme → Untersammlungen → Serien.
    // Show library: Serien → Filme → Untersammlungen.
    return _inShowLibrary
        ? [...related(shows: true), ...related(shows: false), ...own]
        : [...related(shows: false), ...own, ...related(shows: true)];
  }

  List<Widget> _buildExtraSections(
    BuildContext context, {
    required List<_ExtraSection> sections,
    required EdgeInsets gridPadding,
    required double inset,
    required bool isTv,
  }) {
    final slivers = <Widget>[];
    var offset = totalSize;
    // Start of the section above the one being built, for up-navigation.
    int? previousStart = totalSize > 0 ? 0 : null;
    for (final (index, section) in sections.indexed) {
      slivers.add(_buildSectionTitle(context, section.title, inset: isTv ? inset : 16, isTv: isTv));
      slivers.add(
        SliverPadding(
          padding: gridPadding,
          sliver: buildFocusableGrid(
            items: section.items,
            onRefresh: (_) {},
            collectionId: section.collectionId,
            onListRefresh: section.collectionId == null ? ContentChanges.instance.changed : null,
            indexOffset: offset,
            previousSectionStart: previousStart,
            nextSectionCount: index + 1 < sections.length ? sections[index + 1].items.length : 0,
            widthForColumnCount: _widthForColumnCount(context),
          ),
        ),
      );
      previousStart = offset;
      offset += section.items.length;
    }
    return slivers;
  }

  /// A TV shows as many side by side as in the library.
  double? _widthForColumnCount(BuildContext context) => PlatformDetector.isTV()
      ? MediaQuery.sizeOf(context).width - SideNavigationRailState.collapsedWidthForContext(context) - 16
      : null;

  /// Custom fork: arrow back, summary and actions one below the other. They are
  /// far from aligned, so the framework did not find the arrow.
  void _focusActions() => actionBarKey.currentState?.requestFocusOnFirst();

  void _focusBack() {
    _backFocusNode.requestFocus();
    if (scrollController.hasClients) {
      unawaited(scrollController.animateTo(0, duration: const Duration(milliseconds: 200), curve: Curves.easeOut));
    }
  }

  void _focusSummaryOr(VoidCallback other) {
    if (_collection.summary?.isNotEmpty ?? false) {
      _summaryFocusNode.requestFocus();
    } else {
      other();
    }
  }

  /// Section heading above the extra sections.
  Widget _buildSectionTitle(BuildContext context, String text, {required double inset, required bool isTv}) {
    final style = Theme.of(
      context,
    ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.bold, fontSize: isTv ? 28 : null);
    return SliverToBoxAdapter(
      child: Padding(
        padding: EdgeInsets.fromLTRB(inset, 8, inset, 0),
        child: Text(text, style: style),
      ),
    );
  }

  @override
  List<FocusableAction> getAppBarActions() {
    if (widget.isOffline) return _downloadsFolderActions();
    final ruleKey = syncRuleKey;
    // Select the specific bool we care about so unrelated DownloadProvider
    // ticks (e.g. active download progress) don't rebuild the action row.
    final hasRule = context.select<DownloadProvider, bool>((p) => p.hasSyncRule(ruleKey));

    return [
      if (hasItems) ...[
        FocusableAction(debugLabel: 'collection_play', icon: Symbols.play_arrow_rounded, tooltip: t.common.play, onPressed: playItems),
        FocusableAction(debugLabel: 'collection_shuffle', icon: Symbols.shuffle_rounded, tooltip: t.common.shuffle, onPressed: shufflePlayItems),
      ],
      // Emptiness is handled inside [_downloadCollection], so the download
      // entry stays visible for empty collections.
      ...buildSyncRuleActions(
        context,
        ruleKey: ruleKey,
        displayTitle: _collection.displayTitle,
        hasRule: hasRule,
        showDownload: true,
        onDownload: _downloadCollection,
      ),
      // Custom fork: reload button (pull-to-refresh needs touch).
      FocusableAction(
        debugLabel: 'collection_refresh',
        refreshSpin: _refreshSpin,
        tooltip: t.common.refresh,
        onPressed: () {
          SubCollectionIndex.invalidate();
          unawaited(_refreshSpin.run(loadItems));
        },
      ),
      // Custom fork: edit name, sort title and labels right here.
      if (supportsMetadataEdit(mediaClient, MediaKind.collection))
        FocusableAction(debugLabel: 'collection_edit', icon: Symbols.edit_rounded, tooltip: t.metadataEdit.editMetadata, onPressed: _editCollection),
    ];
  }

  Future<void> _editCollection() async {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => MetadataEditScreen(metadata: _collection)));
    if (!mounted) return;
    // Labels decide sub-collections; re-read everything after an edit.
    ContentChanges.instance.changed();
  }

  /// The offline header actions: mark the downloaded titles watched or
  /// unwatched, and delete them.
  List<FocusableAction> _downloadsFolderActions() {
    final folderKey = _collection.globalKey;
    final allWatched = context.select<DownloadProvider, bool>(
      (provider) => provider.downloadedCollectionItems(folderKey).every((item) => item.isWatched),
    );
    return [
      if (hasItems)
        FocusableAction(
          icon: allWatched ? Symbols.remove_circle_outline_rounded : Symbols.check_circle_outline_rounded,
          tooltip: allWatched ? t.mediaMenu.markAsUnwatched : t.mediaMenu.markAsWatched,
          onPressed: () => setDownloadsFolderWatched(context, _collection, watched: !allWatched),
        ),
      FocusableAction(
        icon: Symbols.delete_rounded,
        tooltip: t.downloads.deleteCollectionDownloads,
        onPressed: _deleteDownloads,
        iconColor: Colors.red,
      ),
    ];
  }

  Future<void> _deleteDownloads() async {
    final deleted = await deleteDownloadsFolder(context, _collection);
    if (deleted && mounted) Navigator.pop(context);
  }

  /// The downloaded copy of [artworkPath] in offline mode, else null.
  String? _offlineArtworkPath(String? artworkPath) {
    final serverId = serverIdOrNull(_collection.serverId);
    if (!widget.isOffline || serverId == null) return null;
    return context.read<DownloadProvider>().getArtworkLocalPath(serverId, artworkPath);
  }

  Future<void> _downloadCollection() async {
    if (!hasItems) {
      showErrorSnackBar(context, t.collections.empty);
      return;
    }

    await fetchAndQueueListDownload(
      context,
      client: mediaClient,
      downloadProvider: context.read<DownloadProvider>(),
      fetchItems: () => fetchAllCollectionItemsPaged(
        mediaClient,
        _collection.id,
        libraryId: _collection.libraryId,
        libraryTitle: _collection.libraryTitle,
      ),
      rootMetadata: _collection,
      targetType: ContentTypes.collection,
    );
  }

  /// "10 items · 2007–2013 · PG-13". The year span is only shown once every
  /// item is loaded, so a partially fetched collection never reports a range
  /// narrower than the truth.
  String _metaLine() {
    final count = totalSize > 0 ? totalSize : (_collection.childCount ?? 0);
    final parts = <String>[count == 1 ? t.playlists.oneItem : t.playlists.itemCount(count: count)];
    if (totalSize > 0 && loadedItems.length == totalSize) {
      final years = loadedItems.values.map((i) => i.year).nonNulls.toList();
      if (years.isNotEmpty) {
        final lo = years.reduce(math.min);
        final hi = years.reduce(math.max);
        parts.add(lo == hi ? '$lo' : '$lo–$hi');
      }
    }
    final rating = _collection.contentRating;
    if (rating != null && rating.isNotEmpty) parts.add(rating);
    return parts.join('  ·  ');
  }

  Widget _buildArtwork(double height) {
    final square = _isMusic;
    return ClipRRect(
      borderRadius: BorderRadius.circular(16),
      child: OptimizedMediaImage(
        client: widget.isOffline ? null : mediaClient,
        imagePath: _collection.thumbPath,
        localFilePath: _offlineArtworkPath(_collection.thumbPath),
        imageType: square ? ImageType.square : ImageType.poster,
        width: square ? height : height * 2 / 3,
        height: height,
        fallbackIcon: Symbols.collections_bookmark_rounded,
      ),
    );
  }

  Widget _buildInfo(BuildContext context, {required bool centered, required bool isTv}) {
    final theme = Theme.of(context);
    final tk = tokens(context);
    final summary = _collection.summary;
    final align = centered ? TextAlign.center : TextAlign.start;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: centered ? CrossAxisAlignment.center : CrossAxisAlignment.start,
      children: [
        Text(
          _collection.displayTitle,
          style: theme.textTheme.headlineSmall?.copyWith(fontWeight: FontWeight.bold, fontSize: isTv ? 34 : null),
          textAlign: align,
        ),
        const SizedBox(height: 4),
        Text(
          _metaLine(),
          style: theme.textTheme.bodyMedium?.copyWith(color: tk.textMuted, fontSize: isTv ? 18 : null),
          textAlign: align,
        ),
        if (summary != null && summary.isNotEmpty) ...[
          const SizedBox(height: 12),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 720),
            child: CollapsibleText(
              text: summary,
              maxLines: 3,
              style: theme.textTheme.bodyMedium?.copyWith(color: tk.textMuted, fontSize: isTv ? 18 : null),
              focusNode: _summaryFocusNode,
              onNavigateUp: _focusBack,
              onNavigateDown: _focusActions,
              onNavigateLeft: () {},
              onNavigateRight: () {},
              skipTraversal: false,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildHeader(BuildContext context, {required bool compact, required bool isTv, required double inset}) {
    final topInset = MediaQuery.paddingOf(context).top + kToolbarHeight;
    final actionBar = FocusableActionBar(
      key: actionBarKey,
      spacing: 4,
      actions: getAppBarActions(),
      onNavigateDown: navigateToGrid,
      onNavigateUp: () => _focusSummaryOr(_focusBack),
      onBack: () => Navigator.pop(context),
    );

    if (compact) {
      return Padding(
        padding: EdgeInsets.fromLTRB(inset, topInset + 8, inset, 12),
        child: Column(
          children: [
            _buildArtwork(240),
            const SizedBox(height: 16),
            _buildInfo(context, centered: true, isTv: isTv),
            const SizedBox(height: 16),
            actionBar,
          ],
        ),
      );
    }

    return Padding(
      padding: EdgeInsets.fromLTRB(inset, topInset + 8, inset, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          _buildArtwork(isTv ? 300 : 240),
          const SizedBox(width: 24),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _buildInfo(context, centered: false, isTv: isTv),
                const SizedBox(height: 16),
                actionBar,
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Backdrop art washing the header, scrimmed to the scaffold background
  /// well before the grid starts. Translated with the scroll view so it keeps
  /// a fixed relationship to the header. Collections without `art` fall back
  /// to a blurred poster so the wash still reads as colour, not as a second
  /// copy of the poster.
  Widget _buildBackdropLayer(BuildContext context, {required Size size, required double height}) {
    final theme = Theme.of(context);
    final bg = theme.scaffoldBackgroundColor;
    final containerAspect = size.width / height;
    final artPaths = _collection.heroArtCandidates(containerAspectRatio: containerAspect);
    final usePoster = artPaths.isEmpty;
    final paths = usePoster ? [?_collection.thumbPath] : artPaths;
    if (paths.isEmpty) return const SizedBox.shrink();

    // A poster standing in for a missing backdrop only reads behind a heavy
    // blur, and a full-bleed 40-sigma filter is precisely what the reduced
    // tier exists to avoid. Fall back to the flat surface there, the way the
    // music hero does (now_playing_screen.dart).
    final flattenPoster = usePoster && DevicePerformance.isReduced;

    Widget art = flattenPoster
        ? ColoredBox(color: theme.colorScheme.surfaceContainerHighest)
        : CyclingMediaBackdrop(
            mediaKey: _collection.globalKey,
            imagePaths: usePoster ? paths : _collection.heroRotationPaths(containerAspectRatio: containerAspect),
            fallbackImagePaths: paths,
            client: widget.isOffline ? null : mediaClient,
            localArtworkPathResolver: widget.isOffline ? _offlineArtworkPath : null,
            allowNetwork: !widget.isOffline,
            width: size.width,
            height: height,
            fallbackColor: theme.colorScheme.surfaceContainerHighest,
          );
    if (usePoster && !flattenPoster) {
      art = ClipRect(
        child: ImageFiltered(
          imageFilter: ImageFilter.blur(sigmaX: 40, sigmaY: 40, tileMode: TileMode.clamp),
          child: Transform.scale(scale: 1.15, child: art),
        ),
      );
    }

    // Same eased ramp as the movie/show hero, starting from a 35% global dim
    // so the header text sits on a calmer surface than a full-bleed hero.
    const topAlpha = 0.35;
    const easedAlphas = [0.0, 0.034, 0.125, 0.253, 0.40, 0.547, 0.675, 0.785, 0.798, 0.8];
    const xs = [0.0, 0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 0.875, 0.9375, 1.0];
    const solidStop = 0.9;
    final scrim = RasterizedGradient(
      gradient: LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [
          for (final a in easedAlphas) bg.withValues(alpha: topAlpha + a * (1 - topAlpha)),
          bg,
        ],
        stops: [for (final x in xs) solidStop * x, 1.0],
      ),
    );

    return Positioned(
      top: 0,
      left: 0,
      right: 0,
      height: height,
      child: IgnorePointer(
        child: AnimatedBuilder(
          animation: scrollController,
          builder: (context, child) {
            final offset = scrollController.hasClients ? scrollController.offset : 0.0;
            return Transform.translate(offset: Offset(0, -offset), child: child);
          },
          child: RepaintBoundary(
            child: Stack(fit: StackFit.expand, children: [art, scrim]),
          ),
        ),
      ),
    );
  }

  /// Transparent title bar that fades in once the header scrolls away, plus
  /// the always-visible circular back button (as on the movie/show detail).
  List<Widget> _buildChrome(BuildContext context) {
    final theme = Theme.of(context);
    final statusBar = MediaQuery.paddingOf(context).top;
    final back = DesktopAppBarHelper.buildAdjustedLeading(
      AppBarBackButton(
        style: BackButtonStyle.circular,
        onPressed: () => Navigator.pop(context),
        focusNode: _backFocusNode,
        onNavigateDown: () => _focusSummaryOr(_focusActions),
      ),
      context: context,
    )!;
    // Custom fork: on a TV the arrow scrolls away with the header and no title
    // takes its place, as on the page of a show.
    if (PlatformDetector.isTV()) {
      return [
        Positioned(
          top: 0,
          left: 0,
          child: AnimatedBuilder(
            animation: scrollController,
            builder: (context, child) => Transform.translate(
              offset: Offset(0, scrollController.hasClients ? -scrollController.offset : 0),
              child: child,
            ),
            child: back,
          ),
        ),
      ];
    }
    return [
      Positioned(
        top: 0,
        left: 0,
        right: 0,
        height: statusBar + kToolbarHeight,
        child: AnimatedBuilder(
          animation: scrollController,
          builder: (context, child) {
            final offset = scrollController.hasClients ? scrollController.offset : 0.0;
            final progress = ((offset - _titleFadeStart) / _titleFadeDistance).clamp(0.0, 1.0);
            return IgnorePointer(
              ignoring: progress < 0.5,
              child: ColoredBox(
                color: theme.scaffoldBackgroundColor.withValues(alpha: progress),
                child: Opacity(opacity: progress, child: child),
              ),
            );
          },
          child: Padding(
            padding: EdgeInsets.only(top: statusBar),
            child: Center(
              child: Text(
                _collection.displayTitle,
                style: theme.textTheme.titleLarge,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        ),
      ),
      Positioned(top: 0, left: 0, child: back),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final isTv = PlatformDetector.isTV();
    final compact = size.width < ScreenBreakpoints.mobile;
    final inset = isTv ? TvLayoutConstants.gridHorizontalInset : 16.0;
    final artHeight = compact ? size.height * 0.62 : (isTv ? size.height * 0.7 : 460.0);
    // Own sub-collections first, then those of same-named collections.
    final subs = [
      ..._subCollections,
      for (final sub in _relatedSubCollections)
        if (!_subCollections.any((own) => own.id == sub.id)) sub,
    ];
    final gridPadding = EdgeInsets.symmetric(horizontal: isTv ? inset - 8 : 8);
    final sections = _extraSections(subs);

    return buildDetailScaffold(
      onRefresh: widget.isOffline
          ? null
          : () async {
              CustomUpdater.checkOnRefresh();
              SubCollectionIndex.invalidate();
              await loadItems();
            },
      behind: [_buildBackdropLayer(context, size: size, height: artHeight)],
      slivers: [
        SliverToBoxAdapter(
          child: _buildHeader(context, compact: compact, isTv: isTv, inset: inset),
        ),
        ...buildStateSlivers(),
        // "Alle" heading only when further sections follow below the items.
        if (totalSize > 0 && (subs.isNotEmpty || _relatedSections.isNotEmpty))
          _buildSectionTitle(
            context,
            _collection.libraryTitle ?? _resolvedLibraryTitle ?? t.libraries.groupings.all,
            inset: isTv ? inset : 16,
            isTv: isTv,
          ),
        if (totalSize > 0)
          SliverPadding(
            padding: gridPadding,
            sliver: buildSparseFocusableGrid(
              totalItems: totalSize,
              itemAt: (index) => loadedItems[index],
              onRefresh: updateItem,
              onSkeletonVisible: (index) => ensureIndexLoaded(index, pageSize: _pageSize),
              collectionId: widget.isOffline ? null : _collection.id,
              onListRefresh: widget.isOffline ? loadItems : ContentChanges.instance.changed,
              isOffline: widget.isOffline,
              shape: _isMusic ? CardShape.square : null,
              nextSectionCount: sections.isEmpty ? 0 : sections.first.items.length,
              widthForColumnCount: _widthForColumnCount(context),
            ),
          ),
        // Extra sections below the items: same-named collections of other
        // libraries and the sub-collections. They share the screen-global
        // focus index space (indexOffset), so the D-pad moves between them.
        ..._buildExtraSections(context, sections: sections, gridPadding: gridPadding, inset: inset, isTv: isTv),
      ],
      above: _buildChrome(context),
    );
  }
}

/// A titled grid below the items, without [collectionId] the sub-collections.
typedef _ExtraSection = ({String title, String? collectionId, List<MediaItem> items});

/// Contents of a same-named collection in another library.
typedef _RelatedSection = ({String title, String collectionId, bool isShow, List<MediaItem> items});

/// Members of a collection's sub-collections, keyed by item id.
class _SubCollectionInfo {
  const _SubCollectionInfo(this.members);

  static const empty = _SubCollectionInfo({});

  final Map<String, MediaItem> members;
}
