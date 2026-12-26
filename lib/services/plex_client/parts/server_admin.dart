part of '../../plex_client.dart';

/// Plex Media Server owner/admin dashboard & server-configuration endpoints.
mixin _PlexServerAdminMethods on _PlexClientInternals {
  PlexConfig get config;

  /// Fetch root Plex Media Server identity & active transcoder counter (`GET /`).
  Future<PlexServerIdentityInfo> fetchServerIdentityInfo({
    AbortController? abort,
    bool allowEndpointFailover = false,
  }) async {
    final response = await _getWithFailover(
      '/',
      abort: abort,
      allowEndpointFailover: allowEndpointFailover,
    );
    final container = _getMediaContainer(response) ?? const <String, dynamic>{};
    return PlexServerIdentityInfo.fromJson(container);
  }

  /// Fetch currently playing / paused / buffering streams (`GET /status/sessions`).
  Future<List<PlexActiveSession>> fetchActiveSessions({
    AbortController? abort,
    bool allowEndpointFailover = false,
  }) async {
    final response = await _getWithFailover(
      '/status/sessions',
      abort: abort,
      allowEndpointFailover: allowEndpointFailover,
    );
    final container = _getMediaContainer(response);
    final metadataList = container?['Metadata'];
    if (metadataList is! List) return const [];
    final sessions = <PlexActiveSession>[];
    for (final raw in metadataList) {
      if (raw is! Map) continue;
      try {
        sessions.add(PlexActiveSession.fromJson(Map<String, dynamic>.from(raw)));
      } catch (e) {
        appLogger.d('Skipping malformed Plex session entry', error: e);
      }
    }
    return sessions;
  }

  /// Terminate an active stream on PMS (`GET /status/sessions/terminate`).
  Future<void> terminateSession({required String sessionId, String reason = ''}) async {
    await _getWithFailover(
      '/status/sessions/terminate',
      queryParameters: {
        'sessionId': sessionId,
        if (reason.trim().isNotEmpty) 'reason': reason.trim(),
      },
      allowEndpointFailover: false,
    );
  }

  /// Fetch recent host & PMS CPU/RAM utilization samples (`GET /statistics/resources`).
  Future<List<PlexResourceSample>> fetchResourceStatistics({
    int timespan = 6,
    AbortController? abort,
    bool allowEndpointFailover = false,
  }) async {
    final response = await _getWithFailover(
      '/statistics/resources',
      queryParameters: {'timespan': timespan},
      abort: abort,
      allowEndpointFailover: allowEndpointFailover,
    );
    final container = _getMediaContainer(response);
    final list = container?['StatisticsResources'];
    if (list is! List) return const [];
    final samples = <PlexResourceSample>[
      for (final raw in list)
        if (raw is Map) PlexResourceSample.fromJson(Map<String, dynamic>.from(raw)),
    ]..sort((a, b) => a.at.compareTo(b.at));
    return samples;
  }

  /// Fetch recent LAN/WAN bandwidth samples (`GET /statistics/bandwidth`).
  Future<List<PlexBandwidthSample>> fetchBandwidthStatistics({
    int timespan = 6,
    AbortController? abort,
    bool allowEndpointFailover = false,
  }) async {
    final response = await _getWithFailover(
      '/statistics/bandwidth',
      queryParameters: {'timespan': timespan},
      abort: abort,
      allowEndpointFailover: allowEndpointFailover,
    );
    final container = _getMediaContainer(response);
    final list = container?['StatisticsBandwidth'];
    if (list is! List) return const [];
    final samples = <PlexBandwidthSample>[
      for (final raw in list)
        if (raw is Map) PlexBandwidthSample.fromJson(Map<String, dynamic>.from(raw)),
    ]..sort((a, b) => a.at.compareTo(b.at));
    return samples;
  }

  /// Fetch scheduled Butler maintenance tasks (`GET /butler`).
  Future<List<PlexButlerTask>> fetchButlerTasks({
    AbortController? abort,
    bool allowEndpointFailover = false,
  }) async {
    final response = await _getWithFailover(
      '/butler',
      abort: abort,
      allowEndpointFailover: allowEndpointFailover,
    );
    final data = response.data;
    Object? rawList;
    if (data is Map) {
      final butlerRoot = data['ButlerTasks'];
      if (butlerRoot is Map) {
        rawList = butlerRoot['ButlerTask'];
      }
      rawList ??= _getMediaContainer(response)?['ButlerTask'];
    }
    if (rawList is! List) return const [];
    return [
      for (final raw in rawList)
        if (raw is Map) PlexButlerTask.fromJson(Map<String, dynamic>.from(raw)),
    ];
  }

  /// Trigger a single Butler task immediately (`POST /butler/{taskName}`).
  Future<void> startButlerTask(String taskName) async {
    final response = await _http.post('/butler/${Uri.encodeComponent(taskName)}');
    throwIfHttpError(response);
  }

  /// Stop a running Butler task (`DELETE /butler/{taskName}`).
  Future<void> stopButlerTask(String taskName) async {
    final response = await _http.delete('/butler/${Uri.encodeComponent(taskName)}');
    throwIfHttpError(response);
  }

  /// Stop all currently running Butler tasks (`DELETE /butler`).
  Future<void> stopAllButlerTasks() async {
    final response = await _http.delete('/butler');
    throwIfHttpError(response);
  }

  /// Analyze media files in a library section (`PUT /library/sections/{id}/analyze`).
  Future<void> analyzeLibrarySection(String sectionId) async {
    final response = await _http.put('/library/sections/${Uri.encodeComponent(sectionId)}/analyze');
    throwIfHttpError(response);
  }

  /// Optimize the PMS SQLite database asynchronously (`PUT /library/optimize?async=1`).
  Future<void> optimizeServerDatabase() async {
    final response = await _http.put('/library/optimize', queryParameters: {'async': 1});
    throwIfHttpError(response);
  }

  /// Clean unused metadata bundles asynchronously (`PUT /library/clean/bundles?async=1`).
  Future<void> cleanServerBundles() async {
    final response = await _http.put('/library/clean/bundles', queryParameters: {'async': 1});
    throwIfHttpError(response);
  }

  /// Clear PMS HTTP/photo caches (`DELETE /library/caches`).
  Future<void> deleteLibraryCaches() async {
    final response = await _http.delete('/library/caches');
    throwIfHttpError(response);
  }

  /// Fetch typed server preferences (`GET /:/prefs`).
  Future<List<PlexServerPref>> fetchAllServerPreferences({
    bool includeHidden = false,
    AbortController? abort,
    bool allowEndpointFailover = false,
  }) async {
    final response = await _getWithFailover(
      '/:/prefs',
      abort: abort,
      allowEndpointFailover: allowEndpointFailover,
    );
    final container = _getMediaContainer(response);
    final list = container?['Setting'];
    if (list is! List) return const [];
    final prefs = <PlexServerPref>[];
    for (final raw in list) {
      if (raw is! Map) continue;
      final pref = PlexServerPref.fromJson(Map<String, dynamic>.from(raw));
      if (pref.id.isEmpty) continue;
      if (!includeHidden && pref.hidden) continue;
      prefs.add(pref);
    }
    return prefs;
  }

  /// Save one or more PMS preferences (`PUT /:/prefs?key=value`).
  Future<void> updateServerPreferences(Map<String, String> updates) async {
    if (updates.isEmpty) return;
    final response = await _http.put('/:/prefs', queryParameters: updates);
    throwIfHttpError(response);
    if (this is PlexClient) {
      (this as PlexClient).applyUpdatedServerPrefsLocally(updates);
    }
  }

  /// Token-free local/remote Plex Web Admin URL for advanced server configuration
  /// ( Library folder paths, Remote Access port mapping, Users & Sharing, Webhooks ).
  String buildPlexWebAdminUrl(String machineIdentifier) {
    final base = config.baseUrl.endsWith('/')
        ? config.baseUrl.substring(0, config.baseUrl.length - 1)
        : config.baseUrl;
    if (machineIdentifier.trim().isEmpty) {
      return '$base/web/index.html#!/settings/web/general';
    }
    return '$base/web/index.html#!/settings/server/${Uri.encodeComponent(machineIdentifier)}';
  }
}
