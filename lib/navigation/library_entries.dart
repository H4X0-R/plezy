import 'package:flutter/widgets.dart';

import '../i18n/strings.g.dart';
import '../media/media_kind.dart';
import '../media/media_library.dart';
import '../utils/content_utils.dart';

/// Custom fork: a library that is an entry of the navigation itself, next to
/// home and search.
class LibraryEntry {
  const LibraryEntry({required this.icon, required this.label, this.libraryKey});

  final IconData icon;
  final String label;

  /// Null as long as the libraries are not loaded.
  final String? libraryKey;
}

/// The film and show libraries of [libraries] that are not hidden, in their
/// order. Without any of those it is all that are not hidden. As long as none
/// are known, one entry for films and one for shows keep the place, so that
/// nothing moves once they are.
List<LibraryEntry> libraryEntries(List<MediaLibrary> libraries, Set<String> hiddenKeys) {
  bool isVideo(MediaLibrary library) => library.kind == MediaKind.movie || library.kind == MediaKind.show;
  if (libraries.isEmpty) {
    return [
      LibraryEntry(icon: ContentTypeHelper.getLibraryIcon(MediaKind.movie.id), label: t.libraries.groupings.movies),
      LibraryEntry(icon: ContentTypeHelper.getLibraryIcon(MediaKind.show.id), label: t.libraries.groupings.shows),
    ];
  }
  final shown = [
    for (final library in libraries)
      if (!hiddenKeys.contains(library.globalKey)) library,
  ];
  final videos = shown.where(isVideo).toList();
  final entries = videos.isEmpty ? shown : videos;
  return [
    for (final library in entries)
      LibraryEntry(
        icon: ContentTypeHelper.getLibraryIcon(library.kind.id),
        label: library.serverName != null && entries.where((other) => other.title == library.title).length > 1
            ? '${library.title} (${library.serverName})'
            : library.title,
        libraryKey: library.globalKey,
      ),
  ];
}
