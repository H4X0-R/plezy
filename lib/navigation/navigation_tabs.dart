import 'package:flutter/material.dart';
import 'package:plezy/widgets/app_icon.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../i18n/strings.g.dart';
import '../utils/platform_detector.dart';
import '../utils/custom_fork.dart';
import 'library_entries.dart';

/// Navigation tab identifiers
enum NavigationTabId { discover, explore, libraries, liveTv, search, downloads, settings }

/// Represents a navigation tab with its configuration
class NavigationTab {
  final NavigationTabId id;
  final bool onlineOnly;
  final IconData icon;
  final String Function() getLabel;

  /// Custom fork: the library behind a [NavigationTabId.libraries] tab of its
  /// own; null for all others, and until the libraries are loaded.
  final String? libraryKey;

  const NavigationTab({
    required this.id,
    required this.onlineOnly,
    required this.icon,
    required this.getLabel,
    this.libraryKey,
  });

  /// Custom fork: [tabs] with the libraries themselves in place of their
  /// common tab.
  static List<NavigationTab> withLibraries(List<NavigationTab> tabs, List<LibraryEntry> entries) => [
    for (final tab in tabs)
      if (tab.id != NavigationTabId.libraries)
        tab
      else
        for (final entry in entries)
          NavigationTab(
            id: tab.id,
            onlineOnly: tab.onlineOnly,
            icon: entry.icon,
            getLabel: () => entry.label,
            libraryKey: entry.libraryKey,
          ),
  ];

  /// Where the open page is among [tabs], -1 when it is not there. A library
  /// without a tab of its own counts to the first one.
  static int indexIn(List<NavigationTab> tabs, NavigationTabId selected, String? libraryKey) {
    final exact = tabs.indexWhere((tab) => tab.id == selected && tab.libraryKey == libraryKey);
    return exact >= 0 ? exact : tabs.indexWhere((tab) => tab.id == selected);
  }

  /// A bottom-bar destination whose label is pinned to one line.
  ///
  /// [NavigationDestination] paints a bare [Text] that fills the destination's
  /// share of the bar with no horizontal padding, so a long localized label or
  /// an enlarged system font wraps and the wrapped destination's icon rides up
  /// out of line with its siblings (#2316, #2281). The clamp has to sit here,
  /// on the destination: [NavigationBar]'s own [Material] reinstalls the
  /// ambient text style, so a [DefaultTextStyle] wrapped around the whole bar
  /// never reaches the labels. [NavigationLabelScale] shrinks the text so the
  /// full word usually still fits before this ellipsis applies.
  Widget toDestination() {
    return DefaultTextStyle.merge(
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.ellipsis,
      child: NavigationDestination(
        icon: AppIcon(icon, fill: 1),
        selectedIcon: AppIcon(icon, fill: 1),
        label: getLabel(),
      ),
    );
  }

  /// Get tabs filtered by offline mode and feature availability
  static List<NavigationTab> getVisibleTabs({
    required bool isOffline,
    bool hasLiveTv = false,
    bool hasExplore = false,
  }) {
    return allNavigationTabs.where((tab) {
      if (isOffline && tab.onlineOnly) return false;
      if (tab.id == NavigationTabId.liveTv && !hasLiveTv) return false;
      if (tab.id == NavigationTabId.explore && !hasExplore) return false;
      if (tab.id == NavigationTabId.downloads && !downloadsAvailable) return false;
      return true;
    }).toList();
  }

  /// Resolve which tab the app should open to on launch.
  ///
  /// Offline mode prefers Downloads when available. Online, honours the user's
  /// [preferredStartup] section when it is currently visible, otherwise falls
  /// back to the first visible tab (Home).
  static NavigationTabId resolveDefaultTab({
    required bool isOffline,
    required bool hasLiveTv,
    bool hasExplore = false,
    required NavigationTabId? preferredStartup,
  }) {
    final tabs = getVisibleTabs(isOffline: isOffline, hasLiveTv: hasLiveTv, hasExplore: hasExplore);
    if (isOffline && tabs.any((t) => t.id == NavigationTabId.downloads)) {
      return NavigationTabId.downloads;
    }
    if (preferredStartup != null && tabs.any((t) => t.id == preferredStartup)) {
      return preferredStartup;
    }
    return tabs.first.id;
  }
}

/// Sections offered as a startup destination, in navigation order. Live TV and
/// Explore are listed even while unavailable: startup opens Home and switches
/// once a server or catalog source provides them.
const startupSectionTabs = [
  NavigationTabId.discover,
  NavigationTabId.libraries,
  NavigationTabId.liveTv,
  NavigationTabId.explore,
  NavigationTabId.search,
];

// Label getters (must be top-level for const constructor)
String _getHomeLabel() => t.common.home;
String _getExploreLabel() => t.navigation.explore;
String _getLibrariesLabel() => t.navigation.libraries;
String _getLiveTvLabel() => t.navigation.liveTv;
String _getSearchLabel() => t.common.search;
String _getDownloadsLabel() => t.navigation.downloads;
String _getSettingsLabel() => t.common.settings;

/// All navigation tabs in display order
const allNavigationTabs = [
  NavigationTab(id: NavigationTabId.discover, onlineOnly: true, icon: Symbols.home_rounded, getLabel: _getHomeLabel),
  NavigationTab(
    id: NavigationTabId.libraries,
    onlineOnly: true,
    icon: Symbols.video_library_rounded,
    getLabel: _getLibrariesLabel,
  ),
  NavigationTab(id: NavigationTabId.liveTv, onlineOnly: true, icon: Symbols.live_tv_rounded, getLabel: _getLiveTvLabel),
  NavigationTab(
    id: NavigationTabId.explore,
    onlineOnly: true,
    icon: Symbols.explore_rounded,
    getLabel: _getExploreLabel,
  ),
  NavigationTab(id: NavigationTabId.search, onlineOnly: true, icon: Symbols.search_rounded, getLabel: _getSearchLabel),
  NavigationTab(
    id: NavigationTabId.downloads,
    onlineOnly: false,
    icon: Symbols.download_rounded,
    getLabel: _getDownloadsLabel,
  ),
  NavigationTab(
    id: NavigationTabId.settings,
    onlineOnly: false,
    icon: Symbols.settings_rounded,
    getLabel: _getSettingsLabel,
  ),
];
