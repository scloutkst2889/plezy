import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/navigation/navigation_tabs.dart';

void main() {
  group('NavigationTab.resolveDefaultTab', () {
    test('offline falls back to Settings in lean build without downloads', () {
      expect(
        NavigationTab.resolveDefaultTab(isOffline: true, preferredStartup: null),
        NavigationTabId.settings,
      );
      expect(
        NavigationTab.resolveDefaultTab(isOffline: true, preferredStartup: NavigationTabId.search),
        NavigationTabId.settings,
      );
    });

    test('online honours the preferred section when it is visible', () {
      expect(
        NavigationTab.resolveDefaultTab(isOffline: false, preferredStartup: NavigationTabId.search),
        NavigationTabId.search,
      );
      expect(
        NavigationTab.resolveDefaultTab(
          isOffline: false,
          hasDashboard: true,
          preferredStartup: NavigationTabId.dashboard,
        ),
        NavigationTabId.dashboard,
      );
    });

    test('online defaults to Home when no preference is set', () {
      expect(
        NavigationTab.resolveDefaultTab(isOffline: false, preferredStartup: null),
        NavigationTabId.discover,
      );
    });

    test('online falls back to Home when preferred Explore or Dashboard is unavailable', () {
      expect(
        NavigationTab.resolveDefaultTab(isOffline: false, preferredStartup: NavigationTabId.explore),
        NavigationTabId.discover,
      );
      expect(
        NavigationTab.resolveDefaultTab(isOffline: false, preferredStartup: NavigationTabId.dashboard),
        NavigationTabId.discover,
      );
      expect(
        NavigationTab.resolveDefaultTab(
          isOffline: false,
          hasExplore: true,
          preferredStartup: NavigationTabId.explore,
        ),
        NavigationTabId.explore,
      );
    });
  });

  group('NavigationTab.getVisibleTabs', () {
    test('hides Explore until a catalog source is connected and Dashboard until an owned PMS is online', () {
      final without = NavigationTab.getVisibleTabs(isOffline: false);
      expect(without.map((tab) => tab.id), isNot(contains(NavigationTabId.explore)));
      expect(without.map((tab) => tab.id), isNot(contains(NavigationTabId.dashboard)));

      final withBoth = NavigationTab.getVisibleTabs(isOffline: false, hasExplore: true, hasDashboard: true);
      final ids = withBoth.map((tab) => tab.id).toList();
      expect(ids, contains(NavigationTabId.explore));
      expect(ids, contains(NavigationTabId.dashboard));
      expect(ids.indexOf(NavigationTabId.explore), ids.indexOf(NavigationTabId.search) - 1);
      expect(ids.indexOf(NavigationTabId.dashboard), ids.indexOf(NavigationTabId.search) + 1);
    });

    test('Explore and Dashboard are online-only', () {
      final offline = NavigationTab.getVisibleTabs(isOffline: true, hasExplore: true, hasDashboard: true);
      expect(offline.map((tab) => tab.id), isNot(contains(NavigationTabId.explore)));
      expect(offline.map((tab) => tab.id), isNot(contains(NavigationTabId.dashboard)));
    });
  });
}
