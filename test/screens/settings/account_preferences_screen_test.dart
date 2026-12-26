import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/focus/input_mode_tracker.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/media/account_preferences.dart';
import 'package:plezy/media/account_preferences_source.dart';
import 'package:plezy/media/account_preferences_target.dart';
import 'package:plezy/media/account_ref.dart';
import 'package:plezy/media/media_server_user_profile.dart';
import 'package:plezy/screens/settings/account_preferences_detail_screen.dart';
import 'package:plezy/screens/settings/account_preferences_screen.dart';
import 'package:plezy/services/account_preferences_repository.dart';
import 'package:plezy/theme/mono_theme.dart';
import 'package:plezy/widgets/backend_badge.dart';
import 'package:provider/provider.dart';

/// The Account preferences section edits values that live on a Plex account, so
/// the two things that cannot regress silently are capability gating — a row
/// the backend cannot store must not exist, not merely fail on save — and the
/// optimistic write, which is the only place in settings where the UI shows a
/// value the server has not accepted yet.
void main() {
  const plexRef = AccountRef.plex(accountConnectionId: 'plex.account-1', homeUserUuid: 'home-1');
  const plexRef2 = AccountRef.plex(accountConnectionId: 'plex.account-2', homeUserUuid: 'home-2');

  const plexTarget = AccountPreferenceTarget(ref: plexRef, label: 'Plex', subtitle: 'Kids');
  const plexTarget2 = AccountPreferenceTarget(
    ref: plexRef2,
    label: 'Basement Plex',
    subtitle: 'Owner',
    isDefaultConnection: true,
  );

  setUp(() {
    LocaleSettings.setLocaleSync(AppLocale.en);
  });

  AccountPreferencesRepository repositoryOf(Map<AccountRef, AccountPreferencesSource> sources) {
    final repository = AccountPreferencesRepository(sourceFor: (ref) async => sources[ref]);
    addTearDown(repository.dispose);
    return repository;
  }

  Future<void> pumpSection(
    WidgetTester tester, {
    required AccountPreferencesRepository repository,
    required List<AccountPreferenceTarget> targets,
    bool settle = true,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 1600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      InputModeTracker(
        child: Provider<AccountPreferencesRepository>.value(
          value: repository,
          child: MaterialApp(
            theme: monoTheme(MonoPalette.dark),
            home: AccountPreferencesScreen(targets: targets),
          ),
        ),
      ),
    );
    if (settle) await tester.pumpAndSettle();
  }

  bool switchValueFor(WidgetTester tester, String title) =>
      tester.widget<SwitchListTile>(find.widgetWithText(SwitchListTile, title)).value;

  testWidgets('several accounts are listed and open their own preferences', (tester) async {
    final repository = repositoryOf({
      plexRef: _FakeAccountPreferencesSource(capabilities: AccountPreferencesCapabilities.plex),
      plexRef2: _FakeAccountPreferencesSource(capabilities: AccountPreferencesCapabilities.plex),
    });

    await pumpSection(tester, repository: repository, targets: const [plexTarget, plexTarget2]);

    expect(find.text('Basement Plex'), findsOneWidget);
    expect(find.text('Owner'), findsOneWidget);
    expect(find.text('Plex'), findsOneWidget);
    expect(find.text('Kids'), findsOneWidget);
    expect(find.byType(BackendBadge), findsNWidgets(2));
    expect(find.byType(AccountPreferencesBody), findsNothing);

    await tester.tap(find.text('Basement Plex'));
    await tester.pumpAndSettle();

    expect(find.byType(AccountPreferencesDetailScreen), findsOneWidget);
    expect(find.text('Preferred audio language'), findsOneWidget);
  });

  testWidgets('the picker preserves the resolved account order', (tester) async {
    final repository = repositoryOf({
      plexRef: _FakeAccountPreferencesSource(capabilities: AccountPreferencesCapabilities.plex),
      plexRef2: _FakeAccountPreferencesSource(capabilities: AccountPreferencesCapabilities.plex),
    });

    await pumpSection(tester, repository: repository, targets: const [plexTarget, plexTarget2]);

    expect(tester.getTopLeft(find.text('Plex')).dy, lessThan(tester.getTopLeft(find.text('Basement Plex')).dy));
  });

  testWidgets('a single account skips the picker and edits in place', (tester) async {
    final repository = repositoryOf({
      plexRef: _FakeAccountPreferencesSource(capabilities: AccountPreferencesCapabilities.plex),
    });

    await pumpSection(tester, repository: repository, targets: const [plexTarget]);

    expect(find.byType(AccountPreferencesBody), findsOneWidget);
    expect(find.byType(AccountPreferencesDetailScreen), findsNothing);
    expect(find.text('Kids'), findsNothing);
    expect(find.text('Account preferences'), findsOneWidget);
    expect(find.text('Preferred audio language'), findsOneWidget);
  });

  testWidgets('no accounts leaves an empty state instead of an empty list', (tester) async {
    final repository = repositoryOf(const {});

    await pumpSection(tester, repository: repository, targets: const []);

    expect(find.text('No accounts to configure'), findsOneWidget);
    expect(find.byType(AccountPreferencesBody), findsNothing);
  });

  testWidgets('a Plex account gets the Plex-only rows and no library card', (tester) async {
    final repository = repositoryOf({
      plexRef: _FakeAccountPreferencesSource(capabilities: AccountPreferencesCapabilities.plex),
    });

    await pumpSection(tester, repository: repository, targets: const [plexTarget]);

    expect(find.text('SDH subtitles'), findsOneWidget);
    expect(find.text('Forced subtitles'), findsOneWidget);
    expect(find.text('Personal media'), findsOneWidget);
    expect(find.text('Watched indicators'), findsOneWidget);
    expect(find.text('Ratings & reviews'), findsOneWidget);

    expect(find.text('Library'), findsNothing);
    expect(find.text('Show missing episodes'), findsNothing);
    expect(find.text('Hide watched items in Latest'), findsNothing);
  });

  testWidgets('current values are read from the account', (tester) async {
    final autoSelectTitle = t.accountPreferences.autoSelectAudio;
    final repository = repositoryOf({
      plexRef: _FakeAccountPreferencesSource(
        capabilities: AccountPreferencesCapabilities.plex,
        values: const {
          AccountPreferenceKey.preferredAudioLanguage: 'de',
          AccountPreferenceKey.subtitleMode: SubtitlePlaybackMode.onlyForced,
          AccountPreferenceKey.autoSelectAudio: true,
        },
      ),
    });

    await pumpSection(tester, repository: repository, targets: const [plexTarget]);

    expect(find.text('German'), findsOneWidget);
    expect(find.text('Only forced subtitles'), findsOneWidget);
    expect(find.text('No preference'), findsOneWidget);
    expect(switchValueFor(tester, autoSelectTitle), isTrue);
  });

  testWidgets('a rejected write shows the new value, then reverts and reports', (tester) async {
    final autoSelectTitle = t.accountPreferences.autoSelectAudio;
    final gate = Completer<void>();
    final source = _FakeAccountPreferencesSource(
      capabilities: AccountPreferencesCapabilities.plex,
      values: const {AccountPreferenceKey.autoSelectAudio: true},
      writeGate: gate,
      rejectWrites: true,
    );
    final repository = repositoryOf({plexRef: source});

    await pumpSection(tester, repository: repository, targets: const [plexTarget]);
    expect(switchValueFor(tester, autoSelectTitle), isTrue);

    await tester.tap(find.text(autoSelectTitle));
    await tester.pump();
    expect(
      switchValueFor(tester, autoSelectTitle),
      isFalse,
      reason: 'the picked value must appear before the server has answered',
    );

    await tester.tap(find.text(autoSelectTitle));
    await tester.pump();
    expect(switchValueFor(tester, autoSelectTitle), isFalse);

    gate.complete();
    await tester.pumpAndSettle();

    expect(source.writes, hasLength(1));
    expect(source.writes.single.boolAt(AccountPreferenceKey.autoSelectAudio), isFalse);
    expect(
      switchValueFor(tester, autoSelectTitle),
      isTrue,
      reason: 'a rejected write must leave the account value on screen',
    );
    expect(find.text('Could not save changes. Try again.'), findsOneWidget);
  });

  testWidgets('an accepted write keeps the new value', (tester) async {
    final autoSelectTitle = t.accountPreferences.autoSelectAudio;
    final source = _FakeAccountPreferencesSource(
      capabilities: AccountPreferencesCapabilities.plex,
      values: const {AccountPreferenceKey.autoSelectAudio: true},
    );
    final repository = repositoryOf({plexRef: source});

    await pumpSection(tester, repository: repository, targets: const [plexTarget]);

    await tester.tap(find.text(autoSelectTitle));
    await tester.pumpAndSettle();

    expect(source.writes, hasLength(1));
    expect(switchValueFor(tester, autoSelectTitle), isFalse);
    expect(repository.cached(plexRef)?.autoSelectAudio, isFalse);
    expect(find.text('Could not save changes. Try again.'), findsNothing);
  });

  testWidgets('switching the inline account during a write keeps the new account on screen', (tester) async {
    final autoSelectTitle = t.accountPreferences.autoSelectAudio;
    final gate = Completer<void>();
    final original = _FakeAccountPreferencesSource(
      capabilities: AccountPreferencesCapabilities.plex,
      values: const {AccountPreferenceKey.autoSelectAudio: true},
      writeGate: gate,
    );
    final sources = <AccountRef, AccountPreferencesSource>{
      plexRef2: original,
      plexRef: _FakeAccountPreferencesSource(
        capabilities: AccountPreferencesCapabilities.plex,
        values: const {AccountPreferenceKey.preferredAudioLanguage: 'fra'},
      ),
    };
    final repository = repositoryOf(sources);
    await pumpSection(tester, repository: repository, targets: const [plexTarget2]);
    await tester.tap(find.text(autoSelectTitle));
    await tester.pump();
    sources.remove(plexRef2);
    repository.clear();
    await pumpSection(tester, repository: repository, targets: const [plexTarget]);
    expect(find.text('French'), findsOneWidget);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('French'), findsOneWidget);
    expect(repository.cached(plexRef2), isNull);
    expect(repository.cached(plexRef)?.preferredAudioLanguage, 'fra');
  });

  testWidgets('same-account credential replacement reloads a pending preferences body', (tester) async {
    final gate = Completer<void>();
    final sources = <AccountRef, AccountPreferencesSource>{
      plexRef: _FakeAccountPreferencesSource(
        capabilities: AccountPreferencesCapabilities.plex,
        values: const {AccountPreferenceKey.preferredAudioLanguage: 'eng'},
        readGate: gate,
      ),
    };
    final repository = repositoryOf(sources);
    await pumpSection(tester, repository: repository, targets: const [plexTarget], settle: false);
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    sources[plexRef] = _FakeAccountPreferencesSource(
      capabilities: AccountPreferencesCapabilities.plex,
      values: const {AccountPreferenceKey.preferredAudioLanguage: 'fra'},
    );
    repository.invalidate(plexRef);
    await tester.pumpAndSettle();
    expect(find.text('French'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    gate.complete();
    await tester.pumpAndSettle();
    expect(find.text('French'), findsOneWidget);
    expect(find.text('English'), findsNothing);
  });

  testWidgets('an unreachable account offers a retry instead of rows', (tester) async {
    final repository = repositoryOf(const {});

    await pumpSection(tester, repository: repository, targets: const [plexTarget]);

    expect(find.text("Can't reach this account"), findsOneWidget);
    expect(find.text('Preferred audio language'), findsNothing);
    expect(find.text('Retry'), findsOneWidget);
  });
}

class _FakeAccountPreferencesSource implements AccountPreferencesSource {
  _FakeAccountPreferencesSource({
    required this.capabilities,
    Map<AccountPreferenceKey, Object?> values = const {},
    this.writeGate,
    this.readGate,
    this.rejectWrites = false,
  }) : _values = {...values};

  @override
  final AccountPreferencesCapabilities capabilities;
  final Completer<void>? writeGate;
  final Completer<void>? readGate;
  final bool rejectWrites;

  final Map<AccountPreferenceKey, Object?> _values;
  final List<AccountPreferencesPatch> writes = [];

  @override
  Future<AccountPreferences> read() async {
    await readGate?.future;
    return _snapshot();
  }

  @override
  Future<AccountPreferences> write(AccountPreferencesPatch patch, {void Function()? checkCurrent}) async {
    writes.add(patch);
    await writeGate?.future;
    checkCurrent?.call();
    if (rejectWrites) throw const _WriteRejected();
    _values.addAll(patch.values);
    return _snapshot();
  }

  AccountPreferences _snapshot() => AccountPreferences(
    preferredAudioLanguage: _values[AccountPreferenceKey.preferredAudioLanguage] as String?,
    selectAudioByLanguage: _values[AccountPreferenceKey.autoSelectAudio] as bool?,
    preferredSubtitleLanguage: _values[AccountPreferenceKey.preferredSubtitleLanguage] as String?,
    subtitlePlaybackMode: _values[AccountPreferenceKey.subtitleMode] as SubtitlePlaybackMode?,
    rememberAudioSelections: _values[AccountPreferenceKey.rememberAudioSelections] as bool?,
    rememberSubtitleSelections: _values[AccountPreferenceKey.rememberSubtitleSelections] as bool?,
    autoPlayNextEpisode: _values[AccountPreferenceKey.autoPlayNextEpisode] as bool?,
    displayMissingEpisodes: _values[AccountPreferenceKey.displayMissingEpisodes] as bool?,
    hidePlayedInLatest: _values[AccountPreferenceKey.hidePlayedInLatest] as bool?,
    displayCollectionsView: _values[AccountPreferenceKey.displayCollectionsView] as bool?,
    watchedIndicator: _values[AccountPreferenceKey.watchedIndicator] as WatchedIndicatorScope?,
    mediaReviewsVisibility: _values[AccountPreferenceKey.mediaReviewsVisibility] as MediaReviewsVisibility?,
    subtitleAccessibility: _values[AccountPreferenceKey.subtitleAccessibility] as SubtitleAccessibilityPreference?,
    forcedSubtitles: _values[AccountPreferenceKey.forcedSubtitles] as ForcedSubtitlePreference?,
  );
}

class _WriteRejected implements Exception {
  const _WriteRejected();

  @override
  String toString() => '_WriteRejected';
}
