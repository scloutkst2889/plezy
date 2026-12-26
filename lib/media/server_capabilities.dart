/// Static capability flags advertised by a [MediaServerClient] (Plex-only build).
class ServerCapabilities {
  final bool videoTranscoding;
  final bool richHubs;
  final bool numericUserRating;
  final bool userFavorites;
  final bool continueWatchingRemoval;
  final bool externalSubtitleSearch;
  final bool richMetadataEdit;
  final bool scrubThumbnails;
  final bool folderGrouping;
  final bool instantMix;
  final bool libraryChangeEvents;

  const ServerCapabilities({
    this.videoTranscoding = true,
    this.richHubs = false,
    this.numericUserRating = false,
    this.userFavorites = false,
    this.continueWatchingRemoval = false,
    this.externalSubtitleSearch = false,
    this.richMetadataEdit = false,
    this.scrubThumbnails = false,
    this.folderGrouping = false,
    this.instantMix = false,
    this.libraryChangeEvents = false,
  });

  /// Defaults for a Plex server (Live TV / DVR disabled in personal lean build).
  static const ServerCapabilities plex = ServerCapabilities(
    videoTranscoding: true,
    richHubs: true,
    numericUserRating: true,
    userFavorites: false,
    continueWatchingRemoval: true,
    externalSubtitleSearch: true,
    richMetadataEdit: true,
    scrubThumbnails: true,
    folderGrouping: true,
    instantMix: true,
    libraryChangeEvents: true,
  );

  ServerCapabilities copyWith({bool? videoTranscoding}) {
    return ServerCapabilities(
      videoTranscoding: videoTranscoding ?? this.videoTranscoding,
      richHubs: richHubs,
      numericUserRating: numericUserRating,
      userFavorites: userFavorites,
      continueWatchingRemoval: continueWatchingRemoval,
      externalSubtitleSearch: externalSubtitleSearch,
      richMetadataEdit: richMetadataEdit,
      scrubThumbnails: scrubThumbnails,
      folderGrouping: folderGrouping,
      instantMix: instantMix,
      libraryChangeEvents: libraryChangeEvents,
    );
  }
}
