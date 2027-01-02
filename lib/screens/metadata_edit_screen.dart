import 'dart:async';

import '../media/ids.dart';
import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';

import '../focus/focusable_wrapper.dart';
import '../focus/focusable_button.dart';
import '../i18n/strings.g.dart';
import '../media/media_item.dart';
import '../media/media_kind.dart';
import '../metadata_edit/metadata_edit_adapters.dart';
import '../metadata_edit/metadata_edit_models.dart';
import '../profiles/active_profile_provider.dart';
import '../services/found_backgrounds.dart';
import '../services/recent_tags_service.dart';
import '../utils/app_logger.dart';
import '../utils/dialogs.dart';
import '../utils/formatters.dart';
import '../utils/library_refresh_notifier.dart';
import '../utils/provider_extensions.dart';
import '../utils/snackbar_helper.dart';
import '../widgets/app_icon.dart';
import '../widgets/dialog_action_button.dart';
import '../widgets/focusable_list_tile.dart';
import '../widgets/focused_scroll_scaffold.dart';
import '../widgets/loading_indicator_box.dart';
import '../widgets/optimized_media_image.dart';
import '../widgets/tag_edit_dialog.dart';
import 'settings/settings_utils.dart';
import '../services/content_changes.dart';

class MetadataEditScreen extends StatefulWidget {
  final MediaItem metadata;

  /// Custom fork: shows the posters and backgrounds instead of the texts; they
  /// have an entry of their own in the menu.
  final bool artwork;

  const MetadataEditScreen({super.key, required this.metadata, this.artwork = false});

  @override
  State<MetadataEditScreen> createState() => _MetadataEditScreenState();
}

class _MetadataEditScreenState extends State<MetadataEditScreen> {
  MetadataEditAdapter? _adapter;
  MetadataEditDraft? _draft;
  bool _isLoading = true;
  bool _isCommitting = false;
  int _loadGeneration = 0;

  @override
  void initState() {
    super.initState();
    _loadMetadata();
  }

  @override
  void didUpdateWidget(covariant MetadataEditScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_sameMedia(oldWidget.metadata, widget.metadata)) return;

    _adapter = null;
    _draft = null;
    _isLoading = true;
    _loadMetadata();
  }

  Future<void> _loadMetadata() async {
    final generation = ++_loadGeneration;
    final metadata = widget.metadata;
    try {
      final client = context.getMediaClientWithFallback(serverIdOrNull(metadata.serverId));
      final adapter = metadataEditAdapterFor(client);
      if (adapter == null || !adapter.supportsKind(metadata.kind)) {
        if (!mounted || generation != _loadGeneration || !_sameMedia(widget.metadata, metadata)) return;
        setState(() {
          _adapter = adapter;
          _isLoading = false;
        });
        return;
      }
      final draft = await adapter.load(metadata);
      if (!mounted || generation != _loadGeneration || !_sameMedia(widget.metadata, metadata)) return;
      setState(() {
        _adapter = adapter;
        _draft = draft;
        _isLoading = false;
      });
      if (widget.artwork) unawaited(FoundBackgrounds.instance.find(draft.currentItem, adapter.mediaClient));
    } catch (e, st) {
      appLogger.e('Failed to load metadata editor', error: e, stackTrace: st);
      if (!mounted || generation != _loadGeneration || !_sameMedia(widget.metadata, metadata)) return;
      setState(() => _isLoading = false);
      showErrorSnackBar(context, t.metadataEdit.metadataUpdateFailed);
    }
  }

  /// Custom fork: unsaved edits on back → save (and leave) or discard.
  Future<void> _confirmLeave() async {
    final save = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Änderungen speichern?'),
        content: const Text('Du hast Änderungen, die noch nicht gespeichert sind.'),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Verwerfen')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, true), child: Text(t.common.save)),
        ],
      ),
    );
    if (!mounted || save == null) return;
    if (save) {
      await _save(); // pops the screen on success
    } else {
      setState(() => _draft = null);
      Navigator.pop(context);
    }
  }

  String get _screenTitle => widget.artwork ? t.metadataEdit.artwork : t.metadataEdit.screenTitle;

  bool get _hasChanges {
    final adapter = _adapter;
    final draft = _draft;
    return adapter != null && draft != null && adapter.hasChanges(draft);
  }

  Future<void> _save() async {
    final adapter = _adapter;
    final draft = _draft;
    final metadata = widget.metadata;
    if (adapter == null || draft == null || !_hasChanges || _isCommitting) return;

    setState(() => _isCommitting = true);
    bool success = false;
    try {
      success = await adapter.save(draft);
    } catch (e, st) {
      appLogger.e('Failed to update metadata', error: e, stackTrace: st);
    }
    if (success) _notifyCollectionChanged(metadata);

    if (!mounted) return;
    final ownsCompletion = identical(_draft, draft) && _sameMedia(widget.metadata, metadata);
    setState(() => _isCommitting = false);
    if (!ownsCompletion) return;

    if (success) {
      showSuccessSnackBar(context, t.metadataEdit.metadataUpdated);
      Navigator.pop(context, true);
    } else {
      showErrorSnackBar(context, t.metadataEdit.metadataUpdateFailed);
    }
  }

  Future<void> _editTextField(MetadataEditField field, {bool multiline = false}) async {
    final draft = _draft;
    if (draft == null || _isCommitting) return;
    final currentValue = draft.value<String>(field.id) ?? '';
    final result = await showTextInputDialog(
      context,
      title: field.label,
      labelText: field.label,
      initialValue: currentValue,
      allowEmpty: true,
      multiline: multiline,
    );

    if (result != null && mounted && !_isCommitting && identical(_draft, draft)) {
      setState(() => draft.setValue(field.id, result));
    }
  }

  Future<void> _editDate(MetadataEditField field) async {
    final draft = _draft;
    if (draft == null || _isCommitting) return;
    DateTime initial = DateTime.now();
    final current = draft.value<String>(field.id);
    if (current != null && current.isNotEmpty) {
      final parsed = DateTime.tryParse(current);
      if (parsed != null) initial = parsed;
    }

    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(1800),
      lastDate: DateTime(2200),
      useRootNavigator: false,
    );

    if (picked != null && mounted && !_isCommitting && identical(_draft, draft)) {
      setState(() {
        draft.setValue(field.id, '${picked.year}-${padNumber(picked.month, 2)}-${padNumber(picked.day, 2)}');
      });
    }
  }

  Future<void> _editStringList(MetadataEditField field) async {
    final adapter = _adapter;
    final draft = _draft;
    if (adapter == null || draft == null || _isCommitting) return;
    final profileId = context.read<ActiveProfileProvider>().activeId;
    final serverId = widget.metadata.serverId;
    final recent = (profileId == null || profileId.isEmpty || serverId == null)
        ? const <String>[]
        : RecentTagsService.getRecentTags(profileId: profileId, serverId: serverId, fieldId: field.id);
    final suggestionsFuture = adapter
        .fetchTagSuggestions(draft, field)
        .then(
          (serverTags) => RecentTagsService.mergeSuggestions(
            recent: recent,
            serverTags: serverTags,
            existing: metadataStringList(draft.values[field.id]),
          ),
        )
        .catchError((_) => recent);
    final result = await showScopedDialog<List<String>>(
      context: context,
      builder: (context) => TagEditDialog(
        title: field.label,
        initialTags: metadataStringList(draft.values[field.id]),
        suggestionsFuture: suggestionsFuture,
      ),
    );
    if (result == null || !mounted || _isCommitting || !identical(_draft, draft)) return;
    await _saveTags(adapter, draft, field, result);
  }

  /// Custom fork: tag edits are written right away, on their own, so they
  /// never need the save button. Other pending edits stay pending.
  Future<void> _saveTags(
    MetadataEditAdapter adapter,
    MetadataEditDraft draft,
    MetadataEditField field,
    List<String> result,
  ) async {
    final metadata = widget.metadata;
    final previous = metadataStringList(draft.originalValues[field.id]);
    if (metadataEditStringListEquals(result, previous)) return;

    final profileId = context.read<ActiveProfileProvider>().activeId;
    final serverId = metadata.serverId;
    setState(() {
      draft.setValue(field.id, result);
      _isCommitting = true;
    });
    bool success = false;
    try {
      success = await adapter.saveTagField(draft, field, result);
    } catch (e, st) {
      appLogger.e('Failed to save tags', error: e, stackTrace: st);
    }

    if (success) {
      final added = result.where((tag) => !previous.contains(tag)).toList();
      if (added.isNotEmpty && profileId != null && profileId.isNotEmpty && serverId != null) {
        unawaited(
          RecentTagsService.addRecentTags(added, profileId: profileId, serverId: serverId, fieldId: field.id),
        );
      }
      _notifyCollectionChanged(metadata);
    } else {
      draft.setValue(field.id, previous);
    }

    if (!mounted) return;
    setState(() => _isCommitting = false);
    if (!identical(_draft, draft) || !_sameMedia(widget.metadata, metadata)) return;
    if (success) {
      showSuccessSnackBar(context, t.metadataEdit.metadataUpdated);
    } else {
      showErrorSnackBar(context, t.metadataEdit.metadataUpdateFailed);
    }
  }

  /// Custom fork: names and labels of collections decide how libraries and
  /// parent collections list them; this also drops the sub-collection index.
  void _notifyCollectionChanged(MediaItem metadata) {
    if (metadata.kind == MediaKind.collection) LibraryRefreshNotifier().notifyCollectionsChanged();
    ContentChanges.instance.changed();
  }

  Future<void> _editChoice(MetadataEditField field) async {
    final adapter = _adapter;
    final draft = _draft;
    if (adapter == null || draft == null || _isCommitting) return;
    final current = draft.value<String>(field.id) ?? '';
    final picked = await showSelectionDialog<String>(
      context: context,
      title: field.label,
      options: [for (final option in field.options) DialogOption(value: option.value, title: option.label)],
      currentValue: current,
    );

    if (picked == null || !mounted || _isCommitting || !identical(_draft, draft)) return;
    final result = picked.value;
    if (field.saveMode == MetadataEditSaveMode.immediate) {
      final metadata = widget.metadata;
      final previous = draft.values[field.id];
      setState(() {
        draft.setValue(field.id, result);
        _isCommitting = true;
      });
      bool success = false;
      try {
        success = await adapter.saveImmediateField(draft, field, result);
      } catch (e, st) {
        appLogger.e('Failed to update metadata field', error: e, stackTrace: st);
      }
      if (!mounted) return;
      final ownsCompletion = identical(_draft, draft) && _sameMedia(widget.metadata, metadata);
      setState(() {
        _isCommitting = false;
        if (!success && ownsCompletion && metadataEditValueEquals(draft.values[field.id], result)) {
          draft.setValue(field.id, previous);
        }
      });
      if (!ownsCompletion) return;
      if (!success) showErrorSnackBar(context, t.metadataEdit.metadataUpdateFailed);
    } else {
      setState(() => draft.setValue(field.id, result));
    }
  }

  Future<void> _openArtworkPicker(MetadataEditField field) async {
    final adapter = _adapter;
    final draft = _draft;
    if (adapter == null || draft == null || _isCommitting) return;
    final result = await showScopedDialog<bool>(
      context: context,
      builder: (context) => ArtworkPickerDialog(adapter: adapter, draft: draft, field: field),
    );

    if (result == true && mounted && !_isCommitting && identical(_draft, draft)) {
      await _reloadArtwork();
    }
  }

  Future<void> _reloadArtwork() async {
    final adapter = _adapter;
    final draft = _draft;
    if (adapter == null || draft == null) return;
    try {
      final item = await adapter.reloadItem(draft);
      // What was chosen just now takes the place of the found one.
      if (item != null) await FoundBackgrounds.instance.find(item, adapter.mediaClient);
      if (!mounted) return;
      if (item != null) {
        setState(() => adapter.syncReloadedItem(draft, item));
      }
    } catch (_) {
      // Artwork was already saved by the picker; display will refresh next time.
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return FocusedScrollScaffold(title: Text(_screenTitle), slivers: [LoadingIndicatorBox.sliver]);
    }

    final adapter = _adapter;
    final draft = _draft;
    if (adapter == null || draft == null) {
      return FocusedScrollScaffold(
        title: Text(_screenTitle),
        slivers: [SliverFillRemaining(child: Center(child: Text(t.metadataEdit.metadataUpdateFailed)))],
      );
    }

    final sections = adapter
        .schemaFor(draft)
        .where((section) => section.fields.isNotEmpty && (section.id == 'artwork') == widget.artwork)
        .toList();
    return PopScope(
      // Custom fork: leaving with unsaved edits asks whether to save them.
      canPop: !_isCommitting && !_hasChanges,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && !_isCommitting && _hasChanges) unawaited(_confirmLeave());
      },
      child: FocusedScrollScaffold(
        title: Text(_screenTitle),
        focusableAppBarActions: true,
        actions: [
          if (_isCommitting)
            const Padding(padding: .all(12), child: LoadingIndicatorBox(size: 24))
          else if (!widget.artwork)
            FocusableButton(
              onPressed: _hasChanges ? _save : null,
              child: IconButton(
                onPressed: _hasChanges ? _save : null,
                icon: const AppIcon(Symbols.check_rounded, fill: 1),
                tooltip: t.common.save,
              ),
            ),
        ],
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.all(16),
            sliver: SliverList.separated(
              itemCount: sections.length,
              separatorBuilder: (context, index) => const SizedBox(height: 16),
              itemBuilder: (context, index) => _buildSectionCard(adapter, draft, sections[index]),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionCard(MetadataEditAdapter adapter, MetadataEditDraft draft, MetadataEditSection section) {
    return Card(
      child: Column(
        crossAxisAlignment: .start,
        children: [
          if (!widget.artwork)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(section.title, style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: .bold)),
            ),
          for (final field in section.fields) _buildField(adapter, draft, field),
        ],
      ),
    );
  }

  Widget _buildField(MetadataEditAdapter adapter, MetadataEditDraft draft, MetadataEditField field) {
    return switch (field.type) {
      MetadataEditFieldType.text => _buildFieldTile(
        label: field.label,
        value: draft.value<String>(field.id),
        onTap: () => _editTextField(field),
      ),
      MetadataEditFieldType.multilineText => _buildFieldTile(
        label: field.label,
        value: draft.value<String>(field.id),
        onTap: () => _editTextField(field, multiline: true),
      ),
      MetadataEditFieldType.date => _buildFieldTile(
        label: field.label,
        value: draft.value<String>(field.id),
        onTap: () => _editDate(field),
      ),
      MetadataEditFieldType.stringList => _buildFieldTile(
        label: field.label,
        value: metadataStringList(draft.values[field.id]).join(', '),
        onTap: () => _editStringList(field),
      ),
      MetadataEditFieldType.choice => _buildFieldTile(
        label: field.label,
        value: _choiceDisplayValue(field, draft.value<String>(field.id)),
        onTap: () => _editChoice(field),
      ),
      MetadataEditFieldType.artwork => _buildArtworkTile(adapter, draft, field),
    };
  }

  Widget _buildFieldTile({required String label, String? value, required VoidCallback onTap}) {
    final displayValue = (value == null || value.isEmpty) ? t.metadataEdit.notSet : value;
    final isNotSet = value == null || value.isEmpty;
    return FocusableListTile(
      title: Text(label),
      subtitle: Text(
        displayValue,
        maxLines: 2,
        overflow: .ellipsis,
        style: isNotSet
            ? TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant.withValues(alpha: 0.5))
            : null,
      ),
      trailing: const AppIcon(Symbols.chevron_right_rounded),
      // Custom fork: disabled while saving, the row would lose the focus.
      onTap: () {
        if (!_isCommitting) onTap();
      },
      dense: false,
      visualDensity: VisualDensity.standard,
    );
  }

  Widget _buildArtworkTile(MetadataEditAdapter adapter, MetadataEditDraft draft, MetadataEditField field) {
    final artwork = field.artwork!;
    final imagePath = draft.value<String>(field.id);
    return FocusableListTile(
      leading: SizedBox(
        width: artwork.previewWidth,
        height: artwork.previewHeight,
        child: ClipRRect(
          borderRadius: const BorderRadius.all(Radius.circular(4)),
          child: ListenableBuilder(
            listenable: FoundBackgrounds.instance.revision,
            builder: (context, _) => OptimizedMediaImage(
              client: adapter.mediaClient,
              imagePath: artwork.key == _backgrounds
                  ? FoundBackgrounds.instance.choiceFor(draft.currentItem) ?? imagePath
                  : imagePath,
              width: artwork.previewWidth,
              height: artwork.previewHeight,
              fit: artwork.fit == MetadataArtworkFit.contain ? BoxFit.contain : BoxFit.cover,
              imageType: artwork.imageType,
            ),
          ),
        ),
      ),
      title: Text(field.label),
      trailing: const AppIcon(Symbols.chevron_right_rounded),
      onTap: () {
        if (!_isCommitting) _openArtworkPicker(field);
      },
      dense: false,
      visualDensity: VisualDensity.standard,
    );
  }

  String _choiceDisplayValue(MetadataEditField field, String? value) {
    for (final option in field.options) {
      if (option.value == value) return option.label;
    }
    return value == null || value.isEmpty ? t.metadataEdit.notSet : value;
  }
}

bool _sameMedia(MediaItem left, MediaItem right) {
  return left.id == right.id && left.backend == right.backend && left.serverId == right.serverId;
}

/// Custom fork: how Plex calls its backgrounds.
const _backgrounds = 'arts';

class ArtworkPickerDialog extends StatefulWidget {
  final MetadataEditAdapter adapter;
  final MetadataEditDraft draft;
  final MetadataEditField field;

  const ArtworkPickerDialog({super.key, required this.adapter, required this.draft, required this.field});

  @override
  State<ArtworkPickerDialog> createState() => _ArtworkPickerDialogState();
}

class _ArtworkPickerDialogState extends State<ArtworkPickerDialog> {
  List<MetadataArtworkOption>? _artworkList;
  bool _isLoading = true;
  bool _isApplying = false;

  MetadataArtworkConfig get _config => widget.field.artwork!;

  @override
  void initState() {
    super.initState();
    _loadArtwork();
  }

  Future<void> _loadArtwork() async {
    try {
      final artwork = await widget.adapter.fetchArtwork(widget.draft, widget.field);
      if (!mounted) return;
      setState(() {
        _artworkList = _config.key == _backgrounds
            ? FoundBackgrounds.instance.marked(artwork, widget.draft.currentItem)
            : artwork;
        _isLoading = false;
      });
    } catch (e, st) {
      appLogger.e('Failed to load artwork', error: e, stackTrace: st);
      if (!mounted) return;
      setState(() {
        _artworkList = const [];
        _isLoading = false;
      });
    }
  }

  Future<void> _selectArtwork(MetadataArtworkOption artwork) async {
    if (_isApplying) return;
    await _runArtworkUpdate(() => widget.adapter.applyArtworkOption(widget.draft, widget.field, artwork));
  }

  Future<void> _addFromUrl() async {
    final url = await showTextInputDialog(
      context,
      title: t.metadataEdit.fromUrl,
      labelText: t.metadataEdit.imageUrl,
      hintText: t.metadataEdit.enterImageUrl,
    );

    if (url == null || url.isEmpty || !mounted) return;
    await _runArtworkUpdate(() => widget.adapter.applyArtworkFromUrl(widget.draft, widget.field, url));
  }

  Future<void> _runArtworkUpdate(Future<bool> Function() action) async {
    if (_isApplying) return;
    setState(() => _isApplying = true);
    bool success = false;
    try {
      success = await action();
    } catch (e, st) {
      appLogger.e('Artwork update failed', error: e, stackTrace: st);
    }
    if (!mounted) return;
    setState(() => _isApplying = false);
    if (success) {
      ContentChanges.instance.changed();
      showSuccessSnackBar(context, t.metadataEdit.artworkUpdated);
      Navigator.pop(context, true);
    } else {
      showErrorSnackBar(context, t.metadataEdit.artworkUpdateFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_isApplying,
      child: AlertDialog(
        title: Text(_config.selectTitle),
        content: SizedBox(
          width: 500,
          height: 400,
          child: _isLoading ? const Center(child: CircularProgressIndicator()) : _buildArtworkContent(),
        ),
        actions: [
          if (_isApplying) const Padding(padding: .all(8), child: LoadingIndicatorBox(size: 24)),
          DialogActionButton(
            onPressed: _isApplying ? null : _addFromUrl,
            label: t.metadataEdit.fromUrl,
            icon: const AppIcon(Symbols.link_rounded, size: 18),
          ),
          DialogActionButton(
            autofocus: true,
            onPressed: _isApplying ? null : () => Navigator.pop(context),
            label: t.common.cancel,
          ),
        ],
      ),
    );
  }

  Widget _buildArtworkContent() {
    if (_artworkList == null || _artworkList!.isEmpty) {
      return Center(child: Text(t.metadataEdit.noArtworkAvailable));
    }
    return GridView.builder(
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: _config.gridColumns,
        crossAxisSpacing: 8,
        mainAxisSpacing: 8,
        childAspectRatio: _config.gridAspectRatio,
      ),
      itemCount: _artworkList!.length,
      itemBuilder: (context, index) {
        final artwork = _artworkList![index];
        final VoidCallback? onSelect = _isApplying ? null : () => _selectArtwork(artwork);
        return FocusableWrapper(
          borderRadius: 8,
          semanticLabel: artwork.selected
              ? t.metadataEdit.selectedArtworkOption(index: index + 1)
              : t.metadataEdit.artworkOption(index: index + 1),
          canRequestFocus: !_isApplying,
          onSelect: onSelect,
          child: GestureDetector(
            onTap: onSelect,
            child: Stack(
              fit: StackFit.expand,
              children: [
                Container(
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.surfaceContainerHighest,
                    borderRadius: const BorderRadius.all(Radius.circular(8)),
                  ),
                  child: ClipRRect(
                    borderRadius: const BorderRadius.all(Radius.circular(8)),
                    child: OptimizedMediaImage(
                      client: widget.adapter.mediaClient,
                      imagePath: artwork.thumbnailPath,
                      fit: _config.fit == MetadataArtworkFit.contain ? BoxFit.contain : BoxFit.cover,
                      imageType: _config.imageType,
                    ),
                  ),
                ),
                if (artwork.selected)
                  Positioned(
                    right: 6,
                    bottom: 6,
                    child: Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(color: Theme.of(context).colorScheme.primary, shape: BoxShape.circle),
                      child: AppIcon(Symbols.check_rounded, size: 16, color: Theme.of(context).colorScheme.onPrimary),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}
