import '../utils/app_logger.dart';

/// Backend identifier for a media item, library, or server.
///
/// Personal Koyomi Plex-only lean build: only [MediaBackend.plex] is supported.
enum MediaBackend {
  plex;

  String get id => 'plex';

  static MediaBackend fromId(String id) => switch (id) {
    'plex' => MediaBackend.plex,
    _ => throw ArgumentError('Unsupported MediaBackend id in Plex-only build: $id'),
  };

  /// Tolerates legacy/missing values in cached JSON by defaulting to Plex.
  static MediaBackend fromString(String? id) {
    if (id != null && id != 'plex') {
      appLogger.w('Non-Plex MediaBackend id "$id" encountered in cache; defaulting to plex');
    }
    return MediaBackend.plex;
  }
}
