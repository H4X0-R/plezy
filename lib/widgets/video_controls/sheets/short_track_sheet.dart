import 'dart:async';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../../i18n/strings.g.dart';
import '../../../media/ids.dart';
import '../../../media/media_source_info.dart';
import '../../../mpv/mpv.dart';
import '../../../services/home_subtitles.dart';
import '../../../services/online_subtitles.dart';
import '../../../services/playback_subtitle_resolver.dart';
import '../../../utils/language_codes.dart';
import '../../../utils/provider_extensions.dart';
import '../../../utils/subtitle_forced_semantics.dart';
import '../../../utils/track_label_builder.dart';
import '../../app_icon.dart';
import '../../focusable_list_tile.dart';
import '../../overlay_sheet.dart';
import '../helpers/short_track_list.dart';
import '../helpers/track_filter_helper.dart';
import '../helpers/track_selection_helper.dart';
import '../models/track_controls_state.dart';
import 'lean_sheet.dart';
import 'sheet_selection_column.dart';
import 'sheet_split_columns.dart';
import 'track_sheet.dart';

/// Custom fork: the player's menu for sound and subtitles, cut down to the
/// languages. Every pick closes it at once.
///
/// Only the language of the app and English are offered. A subtitle language stands for the one that came with the video, or else the
/// file fetched before, or else, for two languages, the best the internet has.
/// One for the foreign parts only never stands for its language, but is on the
/// search page ([SubtitleSearchSheet]). "Weitere" has all sound tracks
/// with their details ([TrackSheet]).
class ShortTrackSheet extends StatefulWidget {
  const ShortTrackSheet({super.key, required this.player, required this.trackControlsState});

  final Player player;
  final TrackControlsState trackControlsState;

  @override
  State<ShortTrackSheet> createState() => _ShortTrackSheetState();
}

class _ShortTrackSheetState extends State<ShortTrackSheet> {
  static const _columnWidth = LeanSheet.width / 2;

  /// What was turned off last, for the switch to turn on again.
  static ({String item, String track})? _turnedOff;

  /// A remote starts on the lists, which are given an order. One policy for the
  /// whole menu: each keeps its own way back for the arrow keys, and would jump
  /// there after moves another one made.
  final _focusOrder = OrderedTraversalPolicy();

  /// The languages offered, in this order.
  late final List<String> _languages = {LocaleSettings.currentLocale.languageCode, 'en'}.toList();

  /// Those of [_languages] not here yet that were searched for.
  final Set<String> _searched = {};

  /// Those of them the internet has nothing for.
  final Set<String> _none = {};

  TrackControlsState get _state => widget.trackControlsState;

  bool get _searches => _state.canSearchSubtitles && _state.onDownloadSubtitle != null;

  /// Finds out ahead whether there is one at all.
  void _searchAhead(String languageCode) {
    if (!_searched.add(languageCode)) return;
    final client = context.tryGetPlexClientForServer(ServerId(_state.serverId!));
    // At home it is asked for somewhere else first.
    if (client == null || HomeSubtitles.isNear(client)) return;
    unawaited(
      OnlineSubtitles.instance.search(client, _state.ratingKey, languageCode).then<void>((results) {
        if (results.isEmpty && mounted) setState(() => _none.add(languageCode));
        // A search that failed is tried again when its row is picked.
      }, onError: (_) {}),
    );
  }

  void _pick(void Function() select) {
    select();
    OverlaySheetController.of(context).close();
  }

  void _showAll({required bool audio}) {
    final controller = OverlaySheetController.of(context);
    controller.push(
      builder: (_) => TrackSheet(
        player: widget.player,
        trackControlsState: _state,
        audio: audio,
        subtitles: !audio,
        onBack: controller.pop,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return StreamBuilder<Tracks>(
      stream: widget.player.streams.tracks,
      initialData: widget.player.state.tracks,
      builder: (context, tracksSnapshot) => StreamBuilder<TrackSelection>(
        stream: widget.player.streams.track,
        initialData: widget.player.state.track,
        builder: (context, selectionSnapshot) {
          final tracks = tracksSnapshot.data;
          final selection = selectionSnapshot.data ?? widget.player.state.track;
          final audio = _audioTracks(tracks, selection);
          final columns = [
            if (audio.length > 1) _audioColumn(audio),
            if (_state.hasSubtitleControls(tracks)) _subtitleColumn(_subtitleTracks(tracks, selection), selection),
          ];
          return SizedBox(
            width: _columnWidth * columns.length,
            // Headings, lists and buttons each on one line, however long the
            // lists are.
            child: FocusTraversalGroup(
              policy: _focusOrder,
              child: Column(
                mainAxisSize: .min,
                children: [
                  _sideBySide([for (final column in columns) column.heading], crossAxisAlignment: .center),
                  Flexible(
                    child: _sideBySide([
                      for (final (index, column) in columns.indexed)
                        FocusTraversalOrder(order: NumericFocusOrder(index.toDouble()), child: column.list),
                    ]),
                  ),
                  if (columns.any((column) => column.button != null))
                    _sideBySide([for (final column in columns) column.button ?? const SizedBox.shrink()]),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _sideBySide(List<Widget> children, {CrossAxisAlignment crossAxisAlignment = .start}) => switch (children) {
    [final start, final end] => SheetSplitColumns(start: start, end: end, crossAxisAlignment: crossAxisAlignment),
    [final only] => only,
    _ => const SizedBox.shrink(),
  };

  List<ShortTrack> _offered(List<ShortTrack> tracks) => shortTrackList([
    for (final track in tracks)
      if (_languages.contains(track.languageCode)) track,
  ], first: _languages);

  ({Widget heading, Widget list, Widget? button}) _audioColumn(List<ShortTrack> tracks) {
    var rows = _offered(tracks);
    // A film in neither language, or that does not say.
    if (rows.isEmpty) rows = shortTrackList(tracks);
    final playing = tracks.where((track) => track.selected).firstOrNull;
    return (
      heading: LeanHeading(t.videoControls.audioLabel),
      list: SheetSelectionColumn(
        itemCount: rows.length,
        initialIndex: rows.indexWhere((row) => row.selected),
        itemBuilder: (context, index, scope) => _row(scope.keyFor(index), rows[index]),
      ),
      button: rows.length < tracks.length
          ? _more(selected: playing != null && !rows.contains(playing), onTap: () => _showAll(audio: true))
          : null,
    );
  }

  ({Widget heading, Widget list, Widget? button}) _subtitleColumn(List<ShortTrack> tracks, TrackSelection selection) {
    final searches = _searches;
    final found = _offered(tracks);
    ShortTrack? inLanguage(String code) => found.where((track) => track.languageCode == code).firstOrNull;
    // Those not there yet, with what picking them does.
    final online = <String, VoidCallback>{
      if (searches)
        for (final language in _languages)
          if (inLanguage(language) == null) language: _download(language),
    };
    final rows = <Widget Function(Key? key)>[
      if (searches)
        for (final language in _languages)
          switch (inLanguage(language)) {
            final track? => (key) => _row(key, track),
            null => (key) => _onlineRow(key, language, online[language]!),
          }
      else
        for (final track in found) (key) => _row(key, track),
    ];
    final others = [
      for (final track in tracks)
        if (!found.contains(track)) track,
    ];
    final playing = tracks.where((track) => track.selected).firstOrNull;
    final othersPlay = others.contains(playing);
    final on = playing != null || !_isOff(selection);
    final last = tracks.where((track) => _turnedOff == (item: _state.ratingKey, track: track.id)).firstOrNull;
    final turnOn =
        last?.select ??
        [
          for (final language in _languages)
            ?inLanguage(language)?.select ?? (_none.contains(language) ? null : online[language]),
          for (final track in found) track.select,
        ].firstOrNull;
    return (
      heading: LeanHeading.withSwitch(
        t.videoControls.subtitlesLabel,
        value: on,
        onChanged: !on && turnOn == null
            ? null
            : (_) => _pick(() {
                if (!on) return turnOn!();
                _turnedOff = playing == null ? null : (item: _state.ratingKey, track: playing.id);
                _turnOff(selection);
              }),
      ),
      list: SheetSelectionColumn(
        itemCount: rows.length,
        initialIndex: null,
        itemBuilder: (context, index, scope) => rows[index](scope.keyFor(index)),
      ),
      button: _state.canSearchSubtitles
          ? _action(
              icon: Symbols.search_rounded,
              label: t.videoControls.searchSubtitles,
              selected: othersPlay,
              onTap: () => openSubtitleSearch(context, _state, present: others),
            )
          : others.isNotEmpty
          ? _more(selected: othersPlay, onTap: () => _showAll(audio: false))
          : null,
    );
  }

  Widget _row(Key? key, ShortTrack track) => TrackSelectionHelper.buildTrackTile(
    context: context,
    key: key,
    label: TrackLabel(track.name),
    isSelected: track.selected,
    onTap: () => _pick(track.select),
  );

  /// Fetches the best one in [languageCode], which goes on after the menu
  /// closed.
  VoidCallback _download(String languageCode) {
    _searchAhead(languageCode);
    return () => _state.onDownloadSubtitle!(null, languageCode: languageCode, id: languageCode);
  }

  Widget _onlineRow(Key? key, String languageCode, VoidCallback download) {
    final none = _none.contains(languageCode);
    return FocusableListTile(
      key: key,
      // Not disabled, as that would take the focus from the row.
      title: Text(
        LanguageCodes.getLanguageName(languageCode) ?? languageCode,
        style: none ? TextStyle(color: Theme.of(context).disabledColor) : null,
        maxLines: 1,
        overflow: .ellipsis,
      ),
      subtitle: none ? const Text('Keine gefunden', style: TextStyle(fontSize: 12)) : null,
      onTap: none ? () {} : () => _pick(download),
    );
  }

  Widget _more({required bool selected, required VoidCallback onTap}) =>
      _action(icon: Symbols.more_horiz_rounded, label: 'Weitere', selected: selected, onTap: onTap);

  Widget _action({required IconData icon, required String label, required VoidCallback onTap, bool selected = false}) {
    final color = selected ? Theme.of(context).colorScheme.primary : null;
    return FocusableListTile(
      leading: AppIcon(icon, size: 20, color: color),
      horizontalTitleGap: 8,
      minLeadingWidth: 20,
      selected: selected,
      title: Text(
        label,
        style: TextStyle(color: color),
        maxLines: 1,
        overflow: .ellipsis,
      ),
      trailing: selected ? AppIcon(Symbols.check_rounded, fill: 1, color: color) : null,
      onTap: onTap,
    );
  }

  // What there is, and how each is chosen ------------------------------------

  List<ShortTrack> _audioTracks(Tracks? tracks, TrackSelection selection) {
    final state = _state;
    final switchTo = state.onSwitchAudioStreamId;
    final sources = state.sourceAudioTracks;
    if (switchTo != null && sources.length > 1 && (state.isTranscoding || sources.any((track) => track.isExternal))) {
      final playing = playingSourceAudioStreamId(
        tracks: sources,
        selectedStreamId: state.selectedAudioStreamId,
        isTranscoding: state.isTranscoding,
        selection: selection,
        mpvAudioTracks: tracks?.audio ?? const [],
      );
      return [
        for (final track in sources)
          ShortTrack(
            id: 'source ${track.id}',
            languageCode: _code(track.languageCode) ?? _code(track.language),
            label: track.label.primary,
            special: isSpecialAudio(track.title),
            selected: track.id == playing,
            select: () => switchTo(track.id),
          ),
      ];
    }
    final playing = selection.audio?.id;
    return [
      for (final (index, track) in TrackFilterHelper.extractAndFilterTracks<AudioTrack>(
        tracks,
        (t) => t?.audio ?? const [],
      ).indexed)
        ShortTrack(
          id: track.id,
          languageCode: _code(track.language),
          label: TrackLabelBuilder.audioLabel(title: track.title, language: track.language, index: index).primary,
          special: isSpecialAudio(track.title),
          selected: track.id == playing,
          select: () {
            widget.player.selectAudioTrack(track);
            state.onAudioTrackChanged?.call(track);
          },
        ),
    ];
  }

  List<ShortTrack> _subtitleTracks(Tracks? tracks, TrackSelection selection) {
    final state = _state;
    ShortTrack source(MediaSubtitleTrack track, int index, {required bool selected}) {
      final label = track.labelForIndex(index);
      return ShortTrack(
        id: 'source ${track.id}',
        languageCode: _code(track.languageCode) ?? _code(track.language),
        label: label.primary,
        detail: label.secondary,
        special: track.effectiveForced,
        external: track.isExternal,
        selected: selected,
        select: () => state.onSwitchSubtitle!(PlaybackSourceSubtitleChoice.source(track.id)),
      );
    }

    if (state.canUseSourceSubtitles) {
      final playing = playingSourceSubtitleChoice(state, selection);
      return [
        for (final (index, track) in state.sourceSubtitleTracks.indexed)
          source(track, index, selected: !playing.isOff && track.id == playing.sourceStreamId),
      ];
    }
    final loaded = TrackFilterHelper.extractAndFilterTracks<SubtitleTrack>(tracks, (t) => t?.subtitle ?? const []);
    final playing = selection.subtitle?.id;
    ShortTrack player(SubtitleTrack track, int index) {
      final label = TrackLabelBuilder.subtitleLabel(
        title: track.title,
        language: track.language,
        codec: track.codec,
        forced: track.isForced,
        index: index,
      );
      return ShortTrack(
        id: track.id,
        languageCode: _code(track.language),
        label: label.primary,
        detail: label.secondary,
        special: track.effectiveForced,
        external: track.isExternal,
        selected: track.id == playing,
        select: () {
          if (selection.secondarySubtitle?.id == track.id) _turnOffSecondary();
          widget.player.selectSubtitleTrack(track);
          state.onSubtitleTrackChanged?.call(track);
        },
      );
    }

    return [
      for (final (index, track) in loaded.indexed) player(track, index),
      for (final (index, track) in sidecarsNotLoaded(state, loaded).indexed)
        source(track, loaded.length + index, selected: false),
    ];
  }

  bool _isOff(TrackSelection selection) => _state.canUseSourceSubtitles
      ? playingSourceSubtitleChoice(_state, selection).isOff
      : selection.subtitle == null || selection.subtitle!.id == SubtitleTrack.off.id;

  void _turnOff(TrackSelection selection) {
    if (_state.canUseSourceSubtitles) {
      _state.onSwitchSubtitle!(const PlaybackSourceSubtitleChoice.off());
      return;
    }
    if (widget.player.supportsSecondarySubtitles && selection.secondarySubtitle != null) _turnOffSecondary();
    widget.player.selectSubtitleTrack(SubtitleTrack.off);
    _state.onSubtitleTrackChanged?.call(SubtitleTrack.off);
  }

  void _turnOffSecondary() {
    widget.player.selectSecondarySubtitleTrack(SubtitleTrack.off);
    _state.onSecondarySubtitleTrackChanged?.call(SubtitleTrack.off);
  }

  static String? _code(String? language) => language == null ? null : LanguageCodes.getIso6391Code(language);
}
