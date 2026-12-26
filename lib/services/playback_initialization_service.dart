import '../media/ids.dart';
import '../i18n/strings.g.dart';

import '../database/app_database.dart';
import '../media/media_item.dart';
import '../media/media_server_client.dart';
import 'playback_initialization_types.dart';

// Re-export so existing callers (video_player_screen) can keep importing
// PlaybackException / PlaybackInitializationResult / TranscodeFallbackReason
// via this service file.
export 'playback_initialization_types.dart';

/// Coordinates Plex playback initialization.
///
/// Offline media downloads are pruned in the lean Plex-only build, so online
/// playback delegates directly to [MediaServerClient.getPlaybackInitialization].
class PlaybackInitializationService {
  final MediaServerClient? client;
  final AppDatabase? database;

  PlaybackInitializationService({this.client, this.database});

  Future<String?> getOfflineVideoPath(
    ServerId serverId,
    String ratingKey, {
    int mediaIndex = 0,
    String? selectedMediaSourceId,
  }) async => null;

  Future<PlaybackInitializationResult> getPlaybackData(
    PlaybackInitializationOptions options, {
    bool preferOffline = false,
    bool requireOffline = false,
  }) async {
    if (requireOffline || client == null) {
      throw PlaybackException(t.messages.noVideoUrl, reason: PlaybackFailureReason.noPlayableSource);
    }
    return client!.getPlaybackInitialization(options);
  }

  Future<List<PlaybackSubtitleSidecar>> discoverDownloadedSubtitles(
    MediaItem metadata, {
    required String videoPath,
    required int mediaIndex,
  }) async => const [];
}
