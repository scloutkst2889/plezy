import 'dart:math' as math;

import '../../utils/json_utils.dart';

String? nullableString(Object? v) {
  if (v == null) return null;
  final s = v.toString().trim();
  return s.isEmpty ? null : s;
}

double _finiteClamped(Object? raw, double minVal, double maxVal) {
  final d = flexibleDouble(raw);
  if (d == null || !d.isFinite) return minVal;
  return d.clamp(minVal, maxVal);
}

/// Root Plex Media Server identity & runtime summary (`GET /` `MediaContainer`).
class PlexServerIdentityInfo {
  final String friendlyName;
  final String machineIdentifier;
  final String version;
  final String platform;
  final String platformVersion;
  final String? myPlexUsername;
  final String? myPlexSigninState;
  final int transcoderActiveVideoSessions;
  final bool allowMediaDeletion;
  final int? updatedAt;

  const PlexServerIdentityInfo({
    required this.friendlyName,
    required this.machineIdentifier,
    required this.version,
    required this.platform,
    required this.platformVersion,
    this.myPlexUsername,
    this.myPlexSigninState,
    this.transcoderActiveVideoSessions = 0,
    this.allowMediaDeletion = false,
    this.updatedAt,
  });

  factory PlexServerIdentityInfo.fromJson(Map<String, dynamic> json) {
    final name = stringOrEmpty(json['friendlyName']).trim();
    return PlexServerIdentityInfo(
      friendlyName: name.isEmpty ? 'Plex Media Server' : name,
      machineIdentifier: stringOrEmpty(json['machineIdentifier']),
      version: stringOrEmpty(json['version']),
      platform: stringOrEmpty(json['platform']),
      platformVersion: stringOrEmpty(json['platformVersion']),
      myPlexUsername: nullableString(json['myPlexUsername']),
      myPlexSigninState: nullableString(json['myPlexSigninState']),
      transcoderActiveVideoSessions: flexibleIntOrZero(json['transcoderActiveVideoSessions']),
      allowMediaDeletion: flexibleBool(json['allowMediaDeletion']),
      updatedAt: flexibleInt(json['updatedAt']),
    );
  }
}

/// Live playback stream reported by `GET /status/sessions` (`MediaContainer.Metadata[]`).
class PlexActiveSession {
  final String sessionKey;

  /// `Session.id` — required by `/status/sessions/terminate?sessionId=...`.
  /// Falls back to [sessionKey] for display/keying when `Session` is omitted,
  /// while [hasTerminatableSessionId] tracks whether remote termination is supported.
  final String sessionId;
  final bool hasTerminatableSessionId;
  final String ratingKey;
  final String type;
  final String mediaTitle;
  final String? grandparentTitle;
  final String? parentTitle;
  final int? parentIndex;
  final int? index;
  final int? year;
  final String? thumb;
  final int durationMs;
  final int viewOffsetMs;
  final String userTitle;
  final String? userThumb;
  final String playerTitle;
  final String playerProduct;
  final String playerPlatform;
  final String playerState;
  final bool playerLocal;
  final bool playerRelayed;
  final bool playerSecure;
  final String? playerAddress;
  final String location;
  final int bandwidthKbps;
  final String? container;
  final String? resolution;
  final int? bitrateKbps;
  final String? videoCodec;
  final String? audioCodec;
  final int? audioChannels;
  final String videoDecision;
  final String audioDecision;
  final String? subtitleDecision;
  final bool hasTranscodeSession;
  final double? transcodeSpeed;
  final double? transcodeProgress;
  final bool transcodeThrottled;
  final bool transcodeHwDecoding;
  final bool transcodeHwEncoding;
  final String? transcodeHwDecodeTitle;
  final String? transcodeHwEncodeTitle;

  const PlexActiveSession({
    required this.sessionKey,
    required this.sessionId,
    this.hasTerminatableSessionId = true,
    required this.ratingKey,
    required this.type,
    required this.mediaTitle,
    this.grandparentTitle,
    this.parentTitle,
    this.parentIndex,
    this.index,
    this.year,
    this.thumb,
    required this.durationMs,
    required this.viewOffsetMs,
    required this.userTitle,
    this.userThumb,
    required this.playerTitle,
    required this.playerProduct,
    required this.playerPlatform,
    required this.playerState,
    this.playerLocal = false,
    this.playerRelayed = false,
    this.playerSecure = false,
    this.playerAddress,
    this.location = 'lan',
    this.bandwidthKbps = 0,
    this.container,
    this.resolution,
    this.bitrateKbps,
    this.videoCodec,
    this.audioCodec,
    this.audioChannels,
    this.videoDecision = 'directplay',
    this.audioDecision = 'directplay',
    this.subtitleDecision,
    this.hasTranscodeSession = false,
    this.transcodeSpeed,
    this.transcodeProgress,
    this.transcodeThrottled = false,
    this.transcodeHwDecoding = false,
    this.transcodeHwEncoding = false,
    this.transcodeHwDecodeTitle,
    this.transcodeHwEncodeTitle,
  });

  bool get isTranscoding =>
      hasTranscodeSession && (videoDecision == 'transcode' || audioDecision == 'transcode');

  bool get isDirectStream =>
      !isTranscoding && (videoDecision == 'copy' || audioDecision == 'copy');

  double get progressFraction {
    if (durationMs <= 0) return 0.0;
    return (viewOffsetMs / durationMs).clamp(0.0, 1.0);
  }

  String get displayTitle {
    if (type == 'episode') {
      final show = grandparentTitle;
      final epCode = (parentIndex != null && index != null)
          ? 'S${parentIndex!.toString().padLeft(2, '0')}E${index!.toString().padLeft(2, '0')}'
          : (index != null ? 'E$index' : null);
      return [
        if (show != null && show.isNotEmpty) show,
        ?epCode,
        if (mediaTitle.isNotEmpty) mediaTitle,
      ].join(' · ');
    }
    if (type == 'track') {
      final artist = grandparentTitle ?? parentTitle;
      if (artist != null && artist.isNotEmpty) return '$artist — $mediaTitle';
    }
    if (year != null && mediaTitle.isNotEmpty) return '$mediaTitle ($year)';
    return mediaTitle.isEmpty ? 'Untitled' : mediaTitle;
  }

  String get decisionSummaryLabel {
    if (isTranscoding) {
      return (transcodeHwDecoding || transcodeHwEncoding) ? 'Transcode (HW)' : 'Transcode (SW)';
    }
    if (isDirectStream) return 'Direct Stream';
    return 'Direct Play';
  }

  factory PlexActiveSession.fromJson(Map<String, dynamic> json) {
    final userMap = json['User'] is Map ? Map<String, dynamic>.from(json['User'] as Map) : const <String, dynamic>{};
    final playerMap =
        json['Player'] is Map ? Map<String, dynamic>.from(json['Player'] as Map) : const <String, dynamic>{};
    final sessionMap =
        json['Session'] is Map ? Map<String, dynamic>.from(json['Session'] as Map) : const <String, dynamic>{};
    final transcodeMap = json['TranscodeSession'] is Map
        ? Map<String, dynamic>.from(json['TranscodeSession'] as Map)
        : null;

    Map<String, dynamic>? mediaMap;
    final mediaList = json['Media'];
    if (mediaList is List && mediaList.isNotEmpty) {
      for (final candidate in mediaList) {
        if (candidate is Map) {
          final m = Map<String, dynamic>.from(candidate);
          mediaMap ??= m;
          if (flexibleBool(m['selected'])) {
            mediaMap = m;
            break;
          }
        }
      }
    }

    Map<String, dynamic>? partMap;
    final partList = mediaMap?['Part'];
    if (partList is List && partList.isNotEmpty && partList.first is Map) {
      partMap = Map<String, dynamic>.from(partList.first as Map);
    }

    final String? partDecision = nullableString(partMap?['decision'])?.toLowerCase();
    String? streamVideoDecision;
    String? streamAudioDecision;
    String? streamSubDecision;
    String? streamVideoCodec;
    String? streamAudioCodec;
    final streams = partMap?['Stream'];
    if (streams is List) {
      for (final s in streams) {
        if (s is! Map) continue;
        final streamType = flexibleInt(s['streamType']);
        final decision = nullableString(s['decision'])?.toLowerCase();
        final codec = nullableString(s['codec']);
        if (streamType == 1) {
          streamVideoDecision ??= decision;
          streamVideoCodec ??= codec;
        } else if (streamType == 2) {
          streamAudioDecision ??= decision;
          streamAudioCodec ??= codec;
        } else if (streamType == 3) {
          streamSubDecision ??= decision;
        }
      }
    }

    final sessionKey = stringOrEmpty(json['sessionKey']);
    final rawSessionId = stringOrEmpty(sessionMap['id']).trim();
    final rawRes = nullableString(mediaMap?['videoResolution']);
    final formattedRes = switch (rawRes?.toLowerCase()) {
      null || '' => null,
      '4k' || '2160' => '4K',
      '1080' => '1080p',
      '720' => '720p',
      '480' || 'sd' => '480p',
      final other => other.endsWith('p') ? other : '${other}p',
    };

    final videoDecision =
        (nullableString(transcodeMap?['videoDecision'])?.toLowerCase()) ??
        streamVideoDecision ??
        partDecision ??
        'directplay';
    final audioDecision =
        (nullableString(transcodeMap?['audioDecision'])?.toLowerCase()) ??
        streamAudioDecision ??
        partDecision ??
        'directplay';
    final subtitleDecision =
        (nullableString(transcodeMap?['subtitleDecision'])?.toLowerCase()) ?? streamSubDecision;

    final userTitle = stringOrEmpty(userMap['title']).trim();
    final playerTitle = stringOrEmpty(playerMap['title']).trim();

    final rawSpeed = flexibleDouble(transcodeMap?['speed']);
    final rawProgress = flexibleDouble(transcodeMap?['progress']);

    return PlexActiveSession(
      sessionKey: sessionKey,
      sessionId: rawSessionId.isNotEmpty ? rawSessionId : sessionKey,
      hasTerminatableSessionId: rawSessionId.isNotEmpty,
      ratingKey: stringOrEmpty(json['ratingKey']),
      type: stringOrEmpty(json['type']).toLowerCase(),
      mediaTitle: stringOrEmpty(json['title']),
      grandparentTitle: nullableString(json['grandparentTitle']),
      parentTitle: nullableString(json['parentTitle']),
      parentIndex: flexibleInt(json['parentIndex']),
      index: flexibleInt(json['index']),
      year: flexibleInt(json['year']),
      thumb: nullableString(json['grandparentThumb']) ??
          nullableString(json['parentThumb']) ??
          nullableString(json['thumb']),
      durationMs: math.max(0, flexibleIntOrZero(json['duration'])),
      viewOffsetMs: math.max(0, flexibleIntOrZero(json['viewOffset'])),
      userTitle: userTitle.isEmpty ? 'Local User' : userTitle,
      userThumb: nullableString(userMap['thumb']),
      playerTitle: playerTitle.isEmpty ? 'Player' : playerTitle,
      playerProduct: stringOrEmpty(playerMap['product']),
      playerPlatform: stringOrEmpty(playerMap['platform']),
      playerState: stringOrEmpty(playerMap['state']).toLowerCase(),
      playerLocal: flexibleBool(playerMap['local']),
      playerRelayed: flexibleBool(playerMap['relayed']),
      playerSecure: flexibleBool(playerMap['secure']),
      playerAddress: nullableString(playerMap['address']),
      location: nullableString(sessionMap['location'])?.toLowerCase() ??
          (flexibleBool(playerMap['local']) ? 'lan' : 'wan'),
      bandwidthKbps: math.max(0, flexibleIntOrZero(sessionMap['bandwidth'])),
      container: nullableString(transcodeMap?['container']) ?? nullableString(mediaMap?['container']),
      resolution: formattedRes,
      bitrateKbps: flexibleInt(mediaMap?['bitrate']),
      videoCodec: nullableString(transcodeMap?['videoCodec']) ??
          nullableString(mediaMap?['videoCodec']) ??
          streamVideoCodec,
      audioCodec: nullableString(transcodeMap?['audioCodec']) ??
          nullableString(mediaMap?['audioCodec']) ??
          streamAudioCodec,
      audioChannels: flexibleInt(transcodeMap?['audioChannels']) ?? flexibleInt(mediaMap?['audioChannels']),
      videoDecision: videoDecision,
      audioDecision: audioDecision,
      subtitleDecision: subtitleDecision,
      hasTranscodeSession: transcodeMap != null,
      transcodeSpeed: (rawSpeed != null && rawSpeed.isFinite) ? rawSpeed : null,
      transcodeProgress: (rawProgress != null && rawProgress.isFinite) ? rawProgress : null,
      transcodeThrottled: flexibleBool(transcodeMap?['throttled']),
      transcodeHwDecoding: flexibleBool(transcodeMap?['transcodeHwDecoding']),
      transcodeHwEncoding: flexibleBool(transcodeMap?['transcodeHwEncoding']),
      transcodeHwDecodeTitle: nullableString(transcodeMap?['transcodeHwDecodeTitle']),
      transcodeHwEncodeTitle: nullableString(transcodeMap?['transcodeHwEncodeTitle']),
    );
  }
}

/// Resource utilization sample from `GET /statistics/resources`.
class PlexResourceSample {
  final int at;
  final double hostCpuUtilization;
  final double processCpuUtilization;
  final double hostMemoryUtilization;
  final double processMemoryUtilization;

  const PlexResourceSample({
    required this.at,
    required this.hostCpuUtilization,
    required this.processCpuUtilization,
    required this.hostMemoryUtilization,
    required this.processMemoryUtilization,
  });

  factory PlexResourceSample.fromJson(Map<String, dynamic> json) {
    return PlexResourceSample(
      at: flexibleIntOrZero(json['at']),
      hostCpuUtilization: _finiteClamped(json['hostCpuUtilization'], 0.0, 100.0),
      processCpuUtilization: _finiteClamped(json['processCpuUtilization'], 0.0, 100.0),
      hostMemoryUtilization: _finiteClamped(json['hostMemoryUtilization'], 0.0, 100.0),
      processMemoryUtilization: _finiteClamped(json['processMemoryUtilization'], 0.0, 100.0),
    );
  }
}

/// Bandwidth sample from `GET /statistics/bandwidth`.
class PlexBandwidthSample {
  final int at;
  final int? accountId;
  final int? deviceId;
  final int timespanSeconds;
  final bool lan;
  final int bytes;

  const PlexBandwidthSample({
    required this.at,
    this.accountId,
    this.deviceId,
    this.timespanSeconds = 6,
    required this.lan,
    required this.bytes,
  });

  double get megabitsPerSecond {
    final secs = timespanSeconds <= 0 ? 6 : timespanSeconds;
    final clampedBytes = bytes < 0 ? 0 : bytes;
    return (clampedBytes * 8.0) / (secs * 1000000.0);
  }

  factory PlexBandwidthSample.fromJson(Map<String, dynamic> json) {
    final rawTimespan = flexibleInt(json['timespan']);
    return PlexBandwidthSample(
      at: flexibleIntOrZero(json['at']),
      accountId: flexibleInt(json['accountID']),
      deviceId: flexibleInt(json['deviceID']),
      timespanSeconds: (rawTimespan == null || rawTimespan <= 0) ? 6 : rawTimespan,
      lan: flexibleBool(json['lan']),
      bytes: math.max(0, flexibleIntOrZero(json['bytes'])),
    );
  }
}

/// Scheduled maintenance task reported by `GET /butler`.
class PlexButlerTask {
  final String name;
  final String title;
  final String description;
  final int intervalDays;
  final bool scheduleRandomized;
  final bool enabled;

  const PlexButlerTask({
    required this.name,
    required this.title,
    required this.description,
    this.intervalDays = 0,
    this.scheduleRandomized = false,
    this.enabled = true,
  });

  factory PlexButlerTask.fromJson(Map<String, dynamic> json) {
    final name = stringOrEmpty(json['name']);
    final title = stringOrEmpty(json['title']).trim();
    return PlexButlerTask(
      name: name,
      title: title.isEmpty ? name : title,
      description: stringOrEmpty(json['description']),
      intervalDays: flexibleIntOrZero(json['interval']),
      scheduleRandomized: flexibleBool(json['scheduleRandomized']),
      enabled: json['enabled'] == null ? true : flexibleBool(json['enabled']),
    );
  }
}

/// Single enum choice parsed from a Plex `/:/prefs` `enumValues` string (`"0:Never|1:Daily"` or `":Any|eth0:eth0"`).
class PlexServerPrefOption {
  final String value;
  final String label;

  const PlexServerPrefOption({required this.value, required this.label});
}

/// Editable server preference from `GET /:/prefs` (`MediaContainer.Setting[]`).
class PlexServerPref {
  final String id;
  final String label;
  final String summary;
  final String type; // bool, int, double, text
  final String value;
  final String defaultValue;
  final String group;
  final bool hidden;
  final bool advanced;
  final List<PlexServerPrefOption> enumOptions;

  const PlexServerPref({
    required this.id,
    required this.label,
    required this.summary,
    required this.type,
    required this.value,
    required this.defaultValue,
    required this.group,
    this.hidden = false,
    this.advanced = false,
    this.enumOptions = const [],
  });

  static final RegExp _sensitiveIdPattern = RegExp(
    r'(password|passwd|secret|token|apikey|api_key|certificatekey|privatekey)',
    caseSensitive: false,
  );

  bool get isBool => type == 'bool';
  bool get boolValue => value == 'true' || value == '1';
  bool get isSensitive => _sensitiveIdPattern.hasMatch(id);

  bool get isModified {
    if (type == 'double') {
      final a = double.tryParse(value);
      final b = double.tryParse(defaultValue);
      if (a != null && b != null && a.isFinite && b.isFinite) {
        return a != b;
      }
    } else if (type == 'int') {
      final a = int.tryParse(value);
      final b = int.tryParse(defaultValue);
      if (a != null && b != null) {
        return a != b;
      }
    }
    return value != defaultValue;
  }

  PlexServerPref copyWith({String? value}) {
    return PlexServerPref(
      id: id,
      label: label,
      summary: summary,
      type: type,
      value: value ?? this.value,
      defaultValue: defaultValue,
      group: group,
      hidden: hidden,
      advanced: advanced,
      enumOptions: enumOptions,
    );
  }

  static String _normalizePrefScalar(Object? raw, String type) {
    if (raw == null) return '';
    if (type == 'bool') {
      return flexibleBool(raw) ? 'true' : 'false';
    }
    return raw.toString();
  }

  static List<PlexServerPrefOption> parseEnumValues(String? raw) {
    if (raw == null || raw.trim().isEmpty) return const [];
    final options = <PlexServerPrefOption>[];
    final seenValues = <String>{};
    for (final entry in raw.split('|')) {
      if (entry.isEmpty) continue;
      final colon = entry.indexOf(':');
      final String val;
      final String lbl;
      if (colon < 0) {
        val = entry;
        lbl = entry;
      } else {
        val = entry.substring(0, colon);
        final rawLabel = entry.substring(colon + 1);
        lbl = rawLabel.isEmpty ? (val.isEmpty ? '(default)' : val) : rawLabel;
      }
      if (!seenValues.add(val)) continue;
      options.add(PlexServerPrefOption(value: val, label: lbl));
    }
    return options;
  }

  factory PlexServerPref.fromJson(Map<String, dynamic> json) {
    final id = stringOrEmpty(json['id']);
    final label = stringOrEmpty(json['label']).trim();
    final type = (nullableString(json['type']) ?? 'text').toLowerCase();
    final group = (nullableString(json['group']) ?? '').trim();
    return PlexServerPref(
      id: id,
      label: label.isEmpty ? id : label,
      summary: stringOrEmpty(json['summary']),
      type: type,
      value: _normalizePrefScalar(json['value'], type),
      defaultValue: _normalizePrefScalar(json['default'], type),
      group: group.isEmpty ? 'general' : group,
      hidden: flexibleBool(json['hidden']),
      advanced: flexibleBool(json['advanced']),
      enumOptions: parseEnumValues(nullableString(json['enumValues'])),
    );
  }
}
