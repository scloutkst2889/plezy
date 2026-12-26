import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/focus/input_mode_tracker.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/screens/settings/add_connection_screen.dart';
import 'package:plezy/screens/settings/add_plex_account_screen.dart';
import 'package:plezy/theme/mono_theme.dart';
import 'package:plezy/widgets/backend_badge.dart';

/// The "Add connection" picker offers Plex sign-in in the lean Plex-only build.
void main() {
  Widget app(Widget home) => MaterialApp(
    theme: monoTheme(MonoPalette.dark),
    home: InputModeTracker(child: home),
  );

  testWidgets('offers Plex with its badge', (tester) async {
    await tester.pumpWidget(app(const AddConnectionScreen()));
    await tester.pumpAndSettle();

    expect(find.text('Sign in with Plex'), findsOneWidget);

    final badges = tester.widgetList<BackendBadge>(find.byType(BackendBadge)).map((b) => b.backend).toList();
    expect(badges, [MediaBackend.plex]);
  });

  testWidgets('the Plex card opens AddPlexAccountScreen', (tester) async {
    await tester.pumpWidget(app(const AddConnectionScreen()));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Sign in with Plex'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.byType(AddPlexAccountScreen), findsOneWidget);
  });
}
