import 'package:flutter/material.dart';
import 'package:plezy/widgets/app_icon.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../i18n/strings.g.dart';

/// Navigation tab identifiers (Live TV & Offline Downloads removed in lean build).
enum NavigationTabId { discover, explore, libraries, search, dashboard, settings }

class NavigationTab {
  final NavigationTabId id;
  final bool onlineOnly;
  final IconData icon;
  final String Function() getLabel;

  const NavigationTab({required this.id, required this.onlineOnly, required this.icon, required this.getLabel});

  Widget toDestination() {
    return DefaultTextStyle.merge(
      maxLines: 1,
      softWrap: false,
      overflow: TextOverflow.ellipsis,
      child: NavigationDestination(
        icon: AppIcon(icon, fill: 1),
        selectedIcon: AppIcon(icon, fill: 1),
        label: getLabel(),
      ),
    );
  }

  static List<NavigationTab> getVisibleTabs({
    required bool isOffline,
    bool hasExplore = false,
    bool hasDashboard = false,
  }) {
    return allNavigationTabs.where((tab) {
      if (isOffline && tab.onlineOnly) return false;
      if (tab.id == NavigationTabId.explore && !hasExplore) return false;
      if (tab.id == NavigationTabId.dashboard && !hasDashboard) return false;
      return true;
    }).toList();
  }

  static NavigationTabId resolveDefaultTab({
    required bool isOffline,
    bool hasExplore = false,
    bool hasDashboard = false,
    required NavigationTabId? preferredStartup,
  }) {
    final tabs = getVisibleTabs(isOffline: isOffline, hasExplore: hasExplore, hasDashboard: hasDashboard);
    if (preferredStartup != null && tabs.any((t) => t.id == preferredStartup)) {
      return preferredStartup;
    }
    return tabs.first.id;
  }
}

const startupSectionTabs = [
  NavigationTabId.discover,
  NavigationTabId.libraries,
  NavigationTabId.explore,
  NavigationTabId.search,
];

String _getHomeLabel() => t.common.home;
String _getExploreLabel() => t.navigation.explore;
String _getLibrariesLabel() => t.navigation.libraries;
String _getSearchLabel() => t.common.search;
String _getDashboardLabel() => 'Dashboard';
String _getSettingsLabel() => t.common.settings;

const allNavigationTabs = [
  NavigationTab(id: NavigationTabId.discover, onlineOnly: true, icon: Symbols.home_rounded, getLabel: _getHomeLabel),
  NavigationTab(
    id: NavigationTabId.libraries,
    onlineOnly: true,
    icon: Symbols.video_library_rounded,
    getLabel: _getLibrariesLabel,
  ),
  NavigationTab(
    id: NavigationTabId.explore,
    onlineOnly: true,
    icon: Symbols.explore_rounded,
    getLabel: _getExploreLabel,
  ),
  NavigationTab(id: NavigationTabId.search, onlineOnly: true, icon: Symbols.search_rounded, getLabel: _getSearchLabel),
  NavigationTab(
    id: NavigationTabId.dashboard,
    onlineOnly: true,
    icon: Symbols.monitoring_rounded,
    getLabel: _getDashboardLabel,
  ),
  NavigationTab(
    id: NavigationTabId.settings,
    onlineOnly: false,
    icon: Symbols.settings_rounded,
    getLabel: _getSettingsLabel,
  ),
];
