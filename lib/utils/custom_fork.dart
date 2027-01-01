// Custom fork: feature switches for this personal build.

import 'package:flutter/foundation.dart';

import '../media/media_hub.dart';
import '../services/settings_service.dart' show EpisodePosterMode, SettingsService;
import 'platform_detector.dart';

/// Companion remote (phone as remote for TV/desktop) is removed in every
/// build: no remote button, no setting, no host server.
const bool companionRemoteEnabled = false;

/// Downloads only on phones/tablets. Not on desktop (Windows), Android TV /
/// Fire TV or Apple TV.
bool get downloadsAvailable =>
    !(PlatformDetector.isAppleTV() || PlatformDetector.isTV() || PlatformDetector.isDesktopOS());

/// Custom fork: no "add to playlist" and no watchlist (Merkliste) anywhere.
const bool playlistsAndWatchlistEnabled = false;

/// Custom fork: libraries only show the Browse view (no Recommended,
/// Collections, Playlists or Genres tabs).
const bool libraryExtraTabsEnabled = false;

/// Custom fork: the navigation on the left has no "Libraries" entry; the film
/// and show libraries stand there themselves, between home and search.
const bool librariesEntryEnabled = false;

/// Custom fork: nothing on the server can be deleted from the app (films,
/// shows, seasons, episodes, collections, playlists, the trash of a library).
/// That is done in Plex itself. Downloads on the device are not affected.
bool get serverDeletionEnabled => debugServerDeletion;

/// Lets the tests of the code behind it run.
@visibleForTesting
bool debugServerDeletion = false;

/// Custom fork: settings that are hidden on every platform: services
/// (trackers, Seerr), download location, crash reports, debug logging, backup,
/// about and video player navigation (always on instead).
const bool extraSettingsEnabled = false;

/// Custom fork: the playback settings in the player leave out audio output,
/// file info, audio channels and quality (the last two are still among the
/// app's settings).
const bool extraPlayerSettingsEnabled = false;

/// Custom fork: rows on the home screen (e.g. recently added) show portrait
/// series posters instead of wide episode images. "Continue watching" keeps
/// the episode image, and a poster style picked in the settings still wins.
EpisodePosterMode homeRowPosterMode(MediaHub hub) {
  final mode = SettingsService.instance.read(SettingsService.episodePosterMode);
  if (mode != EpisodePosterMode.episodeThumbnail || hub.usesContinueWatchingAction) return mode;
  return EpisodePosterMode.seriesPoster;
}
