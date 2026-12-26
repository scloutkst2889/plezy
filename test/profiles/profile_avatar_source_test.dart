import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/connection/connection.dart';
import 'package:plezy/models/plex/plex_home_user.dart';
import 'package:plezy/profiles/profile.dart';
import 'package:plezy/profiles/profile_avatar_source.dart';
import 'package:plezy/profiles/profile_connection.dart';

PlexAccountConnection _plex(String id, {required DateTime createdAt}) {
  return PlexAccountConnection(
    id: id,
    accountToken: 'token-$id',
    clientIdentifier: 'client-$id',
    accountLabel: 'Plex',
    createdAt: createdAt,
  );
}

PlexHomeUser _homeUser(String uuid, {String thumb = ''}) {
  return PlexHomeUser(
    id: 1,
    uuid: uuid,
    title: 'Home $uuid',
    thumb: thumb,
    hasPassword: false,
    restricted: false,
    updatedAt: null,
    admin: false,
    guest: false,
    protected: false,
  );
}

ProfileConnection _link(String connectionId, {String profileId = 'local-1', String userIdentifier = 'home-a'}) {
  return ProfileConnection(profileId: profileId, connectionId: connectionId, userIdentifier: userIdentifier);
}

Profile _local([String id = 'local-1']) => Profile.local(id: id, displayName: 'Owner', createdAt: DateTime(2026, 1, 1));

String? _resolve({
  required List<Profile> profiles,
  required Map<String, List<ProfileConnection>> links,
  required Map<String, Connection> connections,
  Map<String, List<PlexHomeUser>> plexHome = const {},
  String profileId = 'local-1',
}) {
  return resolveProfileAvatarUrls(
    profiles: profiles,
    connectionsByProfile: links,
    connectionsById: connections,
    plexHomeByConnectionId: plexHome,
  )[profileId];
}

void main() {
  group('resolveProfileAvatarUrls', () {
    test('uses the picture of the oldest linked connection', () {
      final older = _plex('plex-older', createdAt: DateTime(2026, 1, 1));
      final newer = _plex('plex-newer', createdAt: DateTime(2026, 6, 1));

      final url = _resolve(
        profiles: [_local()],
        links: {
          'local-1': [
            _link('plex-newer', userIdentifier: 'home-new'),
            _link('plex-older', userIdentifier: 'home-old'),
          ],
        },
        connections: {'plex-older': older, 'plex-newer': newer},
        plexHome: {
          'plex-older': [_homeUser('home-old', thumb: 'https://plex.tv/users/home-old/avatar')],
          'plex-newer': [_homeUser('home-new', thumb: 'https://plex.tv/users/home-new/avatar')],
        },
      );

      expect(url, 'https://plex.tv/users/home-old/avatar');
    });

    test('resolves a Plex link through the home user the link points at', () {
      final plex = _plex('plex-1', createdAt: DateTime(2026, 1, 1));

      final url = _resolve(
        profiles: [_local()],
        links: {
          'local-1': [_link('plex-1', userIdentifier: 'home-b')],
        },
        connections: {'plex-1': plex},
        plexHome: {
          'plex-1': [
            _homeUser('home-a', thumb: 'https://plex.tv/users/home-a/avatar'),
            _homeUser('home-b', thumb: 'https://plex.tv/users/home-b/avatar'),
          ],
        },
      );

      expect(url, 'https://plex.tv/users/home-b/avatar');
    });

    test('gives no picture for a Plex link with no home user selected', () {
      final plex = _plex('plex-1', createdAt: DateTime(2026, 1, 1));

      final url = _resolve(
        profiles: [_local()],
        links: {
          'local-1': [_link('plex-1', userIdentifier: '')],
        },
        connections: {'plex-1': plex},
        plexHome: {
          'plex-1': [_homeUser('home-a', thumb: 'https://plex.tv/users/home-a/avatar')],
        },
      );

      expect(url, isNull);
    });

    test('gives no picture when the selected home user has a blank thumb', () {
      final plex = _plex('plex-1', createdAt: DateTime(2026, 1, 1));

      final url = _resolve(
        profiles: [_local()],
        links: {
          'local-1': [_link('plex-1', userIdentifier: 'home-a')],
        },
        connections: {'plex-1': plex},
        plexHome: {
          'plex-1': [_homeUser('home-a')],
        },
      );

      expect(url, isNull);
    });

    test('leaves a Plex Home profile on its own thumb', () {
      final plexHomeProfile = Profile.virtualPlexHome(
        connectionId: 'plex-1',
        homeUser: _homeUser('home-a', thumb: 'https://plex.tv/users/home-a/avatar'),
      );
      final borrowed = _plex('plex-2', createdAt: DateTime(2026, 1, 1));

      final url = _resolve(
        profiles: [plexHomeProfile],
        links: {
          plexHomeProfile.id: [_link('plex-2', profileId: plexHomeProfile.id, userIdentifier: 'home-b')],
        },
        connections: {'plex-2': borrowed},
        plexHome: {
          'plex-2': [_homeUser('home-b', thumb: 'https://plex.tv/users/home-b/avatar')],
        },
        profileId: plexHomeProfile.id,
      );

      expect(url, 'https://plex.tv/users/home-a/avatar');
    });

    test('a Plex Home profile with no avatar keeps its initials rather than borrowing one', () {
      final plexHomeProfile = Profile.virtualPlexHome(connectionId: 'plex-1', homeUser: _homeUser('home-a'));
      final borrowed = _plex('plex-2', createdAt: DateTime(2026, 1, 1));

      final url = _resolve(
        profiles: [plexHomeProfile],
        links: {
          plexHomeProfile.id: [_link('plex-2', profileId: plexHomeProfile.id, userIdentifier: 'home-b')],
        },
        connections: {'plex-2': borrowed},
        plexHome: {
          'plex-2': [_homeUser('home-b', thumb: 'https://plex.tv/users/home-b/avatar')],
        },
        profileId: plexHomeProfile.id,
      );

      expect(url, isNull);
    });

    test('gives no picture to a profile with no links', () {
      expect(_resolve(profiles: [_local()], links: const {}, connections: const {}), isNull);
    });

    test('covers every profile so callers can look up by id', () {
      final map = resolveProfileAvatarUrls(
        profiles: [_local('local-1'), _local('local-2')],
        connectionsByProfile: const {},
        connectionsById: const {},
        plexHomeByConnectionId: const {},
      );

      expect(map.keys, containsAll(['local-1', 'local-2']));
    });
  });
}
