import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../focus/input_mode_tracker.dart';
import '../../media/ids.dart';
import '../../media/media_library.dart';
import '../../mixins/mounted_set_state_mixin.dart';
import '../../mixins/refreshable.dart';
import '../../mixins/tab_visibility_aware.dart';
import '../../models/plex/plex_activity.dart';
import '../../models/plex/plex_server_dashboard_models.dart';
import '../../navigation/main_screen_scope.dart';
import '../../providers/multi_server_provider.dart';
import '../../services/plex_client.dart';
import '../../theme/mono_tokens.dart';
import '../../utils/dialogs.dart';
import '../../utils/error_message_utils.dart';
import '../../utils/formatters.dart';
import '../../utils/media_image_helper.dart';
import '../../utils/snackbar_helper.dart';
import '../../widgets/app_icon.dart';
import '../../widgets/desktop_app_bar.dart';
import '../../widgets/optimized_media_image.dart';

/// Native Plex Media Server Dashboard & Server Configuration Screen.
///
/// Provides 3 owner/admin surfaces directly inside Plezy:
/// 1. **Overview** — Live streams (`/status/sessions`) with Direct Play /
///    Transcode HW badges & session termination, background tasks (`/activities`)
///    with cancellation, and live CPU / Memory / LAN+WAN Bandwidth charts.
/// 2. **Libraries & Maintenance** — Per-library Scan / Force Refresh / Analyze /
///    Empty Trash, global Optimize DB / Clean Bundles / Clear Caches, and
///    scheduled Butler task runner (`/butler`).
/// 3. **Server Settings (`/:/prefs`)** — Searchable, group-filtered native
///    editor for PMS preferences with instant toggles, enum pickers, modified
///    indicators, and 1-click Reset to Default.
class PlexServerDashboardScreen extends StatefulWidget {
  final bool standalone;

  const PlexServerDashboardScreen({super.key, this.standalone = false});

  @override
  State<PlexServerDashboardScreen> createState() => _PlexServerDashboardScreenState();
}

class _PlexServerDashboardScreenState extends State<PlexServerDashboardScreen>
    with
        SingleTickerProviderStateMixin,
        FocusableTab,
        TabVisibilityAware,
        Refreshable,
        FullRefreshable,
        MountedSetStateMixin {
  late final TabController _tabController;
  final FocusNode _refreshButtonFocusNode = FocusNode(debugLabel: 'dashboard_refresh');
  final TextEditingController _prefSearchController = TextEditingController();

  String? _selectedServerId;
  bool _isTabVisible = true;
  bool _autoRefresh = true;
  Timer? _pollTimer;

  bool _isLoadingOverview = false;
  bool _isLoadingMaintenance = false;
  bool _isLoadingPrefs = false;
  String? _overviewError;
  String? _maintenanceError;
  String? _prefsError;

  PlexServerIdentityInfo? _identity;
  List<PlexActiveSession> _sessions = const [];
  List<PlexActivity> _activities = const [];
  List<PlexResourceSample> _resources = const [];
  List<PlexBandwidthSample> _bandwidth = const [];

  List<MediaLibrary> _libraries = const [];
  List<PlexButlerTask> _butlerTasks = const [];
  final Set<String> _busyActionKeys = {};

  List<PlexServerPref> _prefs = const [];
  String _selectedPrefGroup = 'all';
  bool _showAdvancedPrefs = false;
  String _prefSearchQuery = '';
  final Set<String> _savingPrefIds = {};

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this);
    _tabController.addListener(_onSubTabChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _syncSelectedServerAndLoad(full: true);
      _armTimerIfNeeded();
    });
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _tabController.removeListener(_onSubTabChanged);
    _tabController.dispose();
    _refreshButtonFocusNode.dispose();
    _prefSearchController.dispose();
    super.dispose();
  }

  @override
  void focusActiveTabIfReady() {
    if (InputModeTracker.isKeyboardMode(context, listen: false)) {
      _refreshButtonFocusNode.requestFocus();
    }
  }

  @override
  void onTabShown() {
    _isTabVisible = true;
    _syncSelectedServerAndLoad(full: false);
    _armTimerIfNeeded();
  }

  @override
  void onTabHidden() {
    _isTabVisible = false;
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  @override
  void refresh() => _refreshCurrentSubTab();

  @override
  void fullRefresh() => _syncSelectedServerAndLoad(full: true);

  @override
  void primeRefresh() => _syncSelectedServerAndLoad(full: true);

  void _onSubTabChanged() {
    if (_tabController.indexIsChanging) return;
    _armTimerIfNeeded();
    if (_tabController.index == 1 && _libraries.isEmpty && _butlerTasks.isEmpty && !_isLoadingMaintenance) {
      unawaited(_loadMaintenance());
    } else if (_tabController.index == 2 && _prefs.isEmpty && !_isLoadingPrefs) {
      unawaited(_loadPreferences());
    }
  }

  void _armTimerIfNeeded() {
    _pollTimer?.cancel();
    _pollTimer = null;
    if (!_isTabVisible || !_autoRefresh || _tabController.index != 0) return;
    _pollTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (mounted && _isTabVisible && _autoRefresh && _tabController.index == 0) {
        unawaited(_loadOverview(silent: true));
      }
    });
  }

  PlexClient? _resolveSelectedClient() {
    if (!mounted) return null;
    final provider = context.read<MultiServerProvider>();
    final ownedIds = provider.ownedOnlinePlexServerIds;
    if (ownedIds.isEmpty) return null;
    final activeId = (_selectedServerId != null && ownedIds.contains(_selectedServerId))
        ? _selectedServerId!
        : ownedIds.first;
    if (_selectedServerId != activeId) {
      _selectedServerId = activeId;
    }
    return provider.getPlexClientForServer(ServerId(activeId));
  }

  void _syncSelectedServerAndLoad({required bool full}) {
    final client = _resolveSelectedClient();
    if (client == null) return;
    unawaited(_loadOverview(silent: !full && _identity != null));
    if (full || _tabController.index == 1) unawaited(_loadMaintenance());
    if (full || _tabController.index == 2) unawaited(_loadPreferences());
  }

  void _refreshCurrentSubTab() {
    switch (_tabController.index) {
      case 0:
        unawaited(_loadOverview(silent: false));
      case 1:
        unawaited(_loadMaintenance());
      case 2:
        unawaited(_loadPreferences());
    }
  }

  Future<void> _loadOverview({required bool silent}) async {
    final client = _resolveSelectedClient();
    if (client == null || (_isLoadingOverview && silent)) return;
    if (!silent) {
      setStateIfMounted(() {
        _isLoadingOverview = true;
        _overviewError = null;
      });
    }
    try {
      final results = await Future.wait([
        client.fetchServerIdentityInfo(),
        client.fetchActiveSessions(),
        client.getActivities(),
        client.fetchResourceStatistics(timespan: 6).catchError((_) => const <PlexResourceSample>[]),
        client.fetchBandwidthStatistics(timespan: 6).catchError((_) => const <PlexBandwidthSample>[]),
      ]);
      if (!mounted) return;
      setState(() {
        _identity = results[0] as PlexServerIdentityInfo;
        _sessions = results[1] as List<PlexActiveSession>;
        _activities = results[2] as List<PlexActivity>;
        _resources = results[3] as List<PlexResourceSample>;
        _bandwidth = results[4] as List<PlexBandwidthSample>;
        _isLoadingOverview = false;
        _overviewError = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoadingOverview = false;
        if (!silent || _identity == null) {
          _overviewError = localizedErrorReason(e);
        }
      });
    }
  }

  Future<void> _loadMaintenance() async {
    final client = _resolveSelectedClient();
    if (client == null) return;
    setStateIfMounted(() {
      _isLoadingMaintenance = true;
      _maintenanceError = null;
    });
    try {
      final results = await Future.wait([
        client.fetchLibraries(),
        client.fetchButlerTasks().catchError((_) => const <PlexButlerTask>[]),
      ]);
      if (!mounted) return;
      final libs = (results[0] as List<MediaLibrary>).where((l) => !l.isShared).toList();
      setState(() {
        _libraries = libs;
        _butlerTasks = results[1] as List<PlexButlerTask>;
        _isLoadingMaintenance = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoadingMaintenance = false;
        _maintenanceError = localizedErrorReason(e);
      });
    }
  }

  Future<void> _loadPreferences() async {
    final client = _resolveSelectedClient();
    if (client == null) return;
    setStateIfMounted(() {
      _isLoadingPrefs = true;
      _prefsError = null;
    });
    try {
      final prefs = await client.fetchAllServerPreferences();
      if (!mounted) return;
      setState(() {
        _prefs = prefs;
        _isLoadingPrefs = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _isLoadingPrefs = false;
        _prefsError = localizedErrorReason(e);
      });
    }
  }

  Future<void> _openPlexWebAdmin(PlexClient client) async {
    final url = Uri.parse(client.buildPlexWebAdminUrl(_identity?.machineIdentifier ?? ''));
    if (await canLaunchUrl(url)) {
      await launchUrl(url, mode: LaunchMode.externalApplication);
    } else if (mounted) {
      showErrorSnackBar(context, 'Could not launch browser for ${url.origin}');
    }
  }

  Future<void> _runGuardedAction(
    String actionKey,
    Future<void> Function(PlexClient client) body, {
    required String successMessage,
    bool reloadOverview = false,
  }) async {
    final client = _resolveSelectedClient();
    if (client == null || _busyActionKeys.contains(actionKey)) return;
    setState(() => _busyActionKeys.add(actionKey));
    try {
      await body(client);
      if (!mounted) return;
      showSuccessSnackBar(context, successMessage);
      if (reloadOverview) unawaited(_loadOverview(silent: true));
    } catch (e) {
      if (mounted) showErrorSnackBar(context, localizedErrorReason(e));
    } finally {
      if (mounted) setState(() => _busyActionKeys.remove(actionKey));
    }
  }

  Future<void> _promptTerminateSession(PlexActiveSession session) async {
    final reasonController = TextEditingController();
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Terminate Playback Stream'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Stop "${session.displayTitle}" for ${session.userTitle} (${session.playerTitle})?'),
            const SizedBox(height: 12),
            TextField(
              controller: reasonController,
              decoration: const InputDecoration(
                labelText: 'Optional message to viewer',
                hintText: 'Server maintenance in progress',
                border: OutlineInputBorder(),
              ),
            ),
          ],
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext, false), child: const Text('Cancel')),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(dialogContext).colorScheme.error),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Terminate'),
          ),
        ],
      ),
    );
    final reason = reasonController.text;
    reasonController.dispose();
    if (confirmed != true || !mounted) return;

    await _runGuardedAction(
      'terminate:${session.sessionId}',
      (client) => client.terminateSession(sessionId: session.sessionId, reason: reason),
      successMessage: 'Terminated stream for ${session.userTitle}',
      reloadOverview: true,
    );
  }

  Future<void> _savePreferenceValue(PlexServerPref pref, String newValue) async {
    final client = _resolveSelectedClient();
    if (client == null || _savingPrefIds.contains(pref.id)) return;
    final previous = pref.value;
    if (previous == newValue) return;

    setState(() {
      _savingPrefIds.add(pref.id);
      _prefs = [
        for (final p in _prefs)
          if (p.id == pref.id) p.copyWith(value: newValue) else p,
      ];
    });

    try {
      await client.updateServerPreferences({pref.id: newValue});
      if (mounted) {
        showSuccessSnackBar(context, 'Saved ${pref.label}');
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _prefs = [
            for (final p in _prefs)
              if (p.id == pref.id) p.copyWith(value: previous) else p,
          ];
        });
        showErrorSnackBar(context, 'Failed to update ${pref.label}: ${localizedErrorReason(e)}');
      }
    } finally {
      if (mounted) setState(() => _savingPrefIds.remove(pref.id));
    }
  }

  Future<void> _promptEditScalarPref(PlexServerPref pref) async {
    final result = await showTextInputDialog(
      context,
      title: pref.label,
      labelText: '${pref.id} (${pref.type})',
      hintText: 'Default: ${pref.defaultValue}',
      initialValue: pref.value,
    );
    if (result == null || !mounted) return;
    final trimmed = result.trim();
    if (pref.type == 'int' && int.tryParse(trimmed) == null) {
      showErrorSnackBar(context, 'Expected an integer value');
      return;
    }
    if (pref.type == 'double' && double.tryParse(trimmed) == null) {
      showErrorSnackBar(context, 'Expected a numeric value');
      return;
    }
    await _savePreferenceValue(pref, pref.type == 'text' ? result : trimmed);
  }

  KeyEventResult _handleRootKeyEvent(FocusNode _, KeyEvent event) {
    if (!widget.standalone && event is KeyDownEvent && event.logicalKey == LogicalKeyboardKey.arrowLeft) {
      final primary = FocusManager.instance.primaryFocus;
      final inTextField = primary?.context?.widget is EditableText;
      if (!inTextField) {
        MainScreenFocusScope.focusSidebarOf(context);
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final multiServer = context.watch<MultiServerProvider>();
    final ownedIds = multiServer.ownedOnlinePlexServerIds;

    if (ownedIds.isEmpty) {
      return Scaffold(
        body: CustomScrollView(
          slivers: [
            CustomAppBar(
              title: const Text('Plex Server Dashboard'),
              automaticallyImplyLeading: widget.standalone,
              pinned: true,
            ),
            const SliverFillRemaining(
              hasScrollBody: false,
              child: Center(
                child: Padding(
                  padding: EdgeInsets.all(24),
                  child: Text('No owned online Plex Media Server is currently connected.'),
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (_selectedServerId == null || !ownedIds.contains(_selectedServerId)) {
      _selectedServerId = ownedIds.first;
    }
    final client = multiServer.getPlexClientForServer(ServerId(_selectedServerId!));

    return Focus(
      onKeyEvent: _handleRootKeyEvent,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: widget.standalone,
          title: Row(
            children: [
              const AppIcon(Symbols.monitoring_rounded, fill: 1, size: 22),
              const SizedBox(width: 10),
              Flexible(
                child: Text(
                  _identity?.friendlyName ?? 'Plex Server Dashboard',
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (ownedIds.length > 1) ...[
                const SizedBox(width: 12),
                DropdownButtonHideUnderline(
                  child: DropdownButton<String>(
                    value: _selectedServerId,
                    items: [
                      for (final id in ownedIds)
                        DropdownMenuItem(
                          value: id,
                          child: Text(multiServer.serverManager.serverDisplayName(ServerId(id))),
                        ),
                    ],
                    onChanged: (next) {
                      if (next == null || next == _selectedServerId) return;
                      setState(() {
                        _selectedServerId = next;
                        _identity = null;
                        _sessions = const [];
                        _activities = const [];
                        _resources = const [];
                        _bandwidth = const [];
                        _libraries = const [];
                        _butlerTasks = const [];
                        _prefs = const [];
                      });
                      _syncSelectedServerAndLoad(full: true);
                    },
                  ),
                ),
              ],
            ],
          ),
          actions: [
            FilterChip(
              label: const Text('Live 5s'),
              selected: _autoRefresh,
              onSelected: (val) {
                setState(() => _autoRefresh = val);
                _armTimerIfNeeded();
              },
            ),
            const SizedBox(width: 8),
            IconButton(
              focusNode: _refreshButtonFocusNode,
              tooltip: 'Refresh',
              icon: const AppIcon(Symbols.refresh_rounded, fill: 1),
              onPressed: _refreshCurrentSubTab,
            ),
            if (client != null)
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: FilledButton.tonalIcon(
                  onPressed: () => unawaited(_openPlexWebAdmin(client)),
                  icon: const AppIcon(Symbols.open_in_new_rounded, size: 18),
                  label: const Text('Web Admin'),
                ),
              ),
          ],
          bottom: TabBar(
            controller: _tabController,
            tabs: [
              Tab(
                icon: const AppIcon(Symbols.dashboard_rounded, size: 18),
                text: _sessions.isEmpty ? 'Overview' : 'Overview (${_sessions.length})',
              ),
              const Tab(
                icon: AppIcon(Symbols.build_rounded, size: 18),
                text: 'Libraries & Maintenance',
              ),
              const Tab(
                icon: AppIcon(Symbols.tune_rounded, size: 18),
                text: 'Server Settings',
              ),
            ],
          ),
        ),
        body: client == null
            ? const Center(child: CircularProgressIndicator())
            : TabBarView(
                controller: _tabController,
                children: [
                  _buildOverviewTab(context, client),
                  _buildMaintenanceTab(context, client),
                  _buildPreferencesTab(context, client),
                ],
              ),
      ),
    );
  }

  // ── TAB 1: OVERVIEW (LIVE MONITOR) ─────────────────────────────────────────

  Widget _buildOverviewTab(BuildContext context, PlexClient client) {
    if (_isLoadingOverview && _identity == null) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_overviewError != null && _identity == null) {
      return _buildErrorRetry(_overviewError!, () => _loadOverview(silent: false));
    }

    final latestResource = _resources.isNotEmpty ? _resources.last : null;
    final bwSeries = _aggregateBandwidthBuckets(_bandwidth);
    final latestLanMbps = bwSeries.isNotEmpty ? bwSeries.last.lanMbps : 0.0;
    final latestWanMbps = bwSeries.isNotEmpty ? bwSeries.last.wanMbps : 0.0;

    return RefreshIndicator(
      onRefresh: () => _loadOverview(silent: false),
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_identity != null) _buildIdentityBanner(context, _identity!),
          const SizedBox(height: 16),

          // Live CPU / RAM / Bandwidth cards in responsive grid
          LayoutBuilder(
            builder: (context, constraints) {
              final wide = constraints.maxWidth >= 860;
              final cards = [
                _buildMetricCard(
                  context,
                  icon: Symbols.memory_rounded,
                  title: 'CPU Utilization',
                  primaryLabel: latestResource == null
                      ? '—'
                      : 'Host ${latestResource.hostCpuUtilization.toStringAsFixed(1)}%',
                  secondaryLabel: latestResource == null
                      ? 'No samples'
                      : 'PMS ${latestResource.processCpuUtilization.toStringAsFixed(1)}%',
                  progress: (latestResource?.hostCpuUtilization ?? 0) / 100.0,
                  primarySeries: [for (final s in _resources) s.hostCpuUtilization],
                  secondarySeries: [for (final s in _resources) s.processCpuUtilization],
                  maxY: 100.0,
                ),
                _buildMetricCard(
                  context,
                  icon: Symbols.storage_rounded,
                  title: 'RAM Utilization',
                  primaryLabel: latestResource == null
                      ? '—'
                      : 'Host ${latestResource.hostMemoryUtilization.toStringAsFixed(1)}%',
                  secondaryLabel: latestResource == null
                      ? 'No samples'
                      : 'PMS ${latestResource.processMemoryUtilization.toStringAsFixed(1)}%',
                  progress: (latestResource?.hostMemoryUtilization ?? 0) / 100.0,
                  primarySeries: [for (final s in _resources) s.hostMemoryUtilization],
                  secondarySeries: [for (final s in _resources) s.processMemoryUtilization],
                  maxY: 100.0,
                ),
                _buildMetricCard(
                  context,
                  icon: Symbols.network_check_rounded,
                  title: 'Streaming Bandwidth',
                  primaryLabel: 'LAN ${latestLanMbps.toStringAsFixed(1)} Mbps',
                  secondaryLabel: 'WAN ${latestWanMbps.toStringAsFixed(1)} Mbps',
                  progress: ((latestLanMbps + latestWanMbps) / 100.0).clamp(0.0, 1.0),
                  primarySeries: [for (final b in bwSeries) b.lanMbps],
                  secondarySeries: [for (final b in bwSeries) b.wanMbps],
                  maxY: math.max(
                    10.0,
                    bwSeries.fold<double>(0, (m, b) => math.max(m, math.max(b.lanMbps, b.wanMbps))) * 1.15,
                  ),
                ),
              ];
              if (!wide) {
                return Column(
                  children: [
                    for (var i = 0; i < cards.length; i++) ...[
                      if (i > 0) const SizedBox(height: 12),
                      cards[i],
                    ],
                  ],
                );
              }
              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var i = 0; i < cards.length; i++) ...[
                    if (i > 0) const SizedBox(width: 12),
                    Expanded(child: cards[i]),
                  ],
                ],
              );
            },
          ),

          const SizedBox(height: 24),
          _buildSectionHeader(
            context,
            icon: Symbols.play_circle_rounded,
            title: 'Now Playing (${_sessions.length})',
            subtitle: _identity != null && _identity!.transcoderActiveVideoSessions > 0
                ? '${_identity!.transcoderActiveVideoSessions} active video transcode(s)'
                : 'Real-time playback & transcode decisions',
          ),
          const SizedBox(height: 10),
          if (_sessions.isEmpty)
            _buildEmptyCard(context, 'No active streams right now.')
          else
            for (final session in _sessions) ...[
              _buildSessionCard(context, client, session),
              const SizedBox(height: 10),
            ],

          const SizedBox(height: 16),
          _buildSectionHeader(
            context,
            icon: Symbols.pending_actions_rounded,
            title: 'Background Activities (${_activities.length})',
            subtitle: 'Library scans, intro/credit detection, thumbnail & sonic analysis',
          ),
          const SizedBox(height: 10),
          if (_activities.isEmpty)
            _buildEmptyCard(context, 'No background tasks running.')
          else
            for (final activity in _activities) ...[
              _buildActivityCard(context, activity),
              const SizedBox(height: 8),
            ],
        ],
      ),
    );
  }

  List<({int at, double lanMbps, double wanMbps})> _aggregateBandwidthBuckets(List<PlexBandwidthSample> raw) {
    if (raw.isEmpty) return const [];
    final byTime = <int, ({double lan, double wan})>{};
    for (final sample in raw) {
      final prev = byTime[sample.at] ?? (lan: 0.0, wan: 0.0);
      final mbps = sample.megabitsPerSecond;
      byTime[sample.at] = sample.lan ? (lan: prev.lan + mbps, wan: prev.wan) : (lan: prev.lan, wan: prev.wan + mbps);
    }
    final keys = byTime.keys.toList()..sort();
    final start = math.max(0, keys.length - 40);
    return [
      for (var i = start; i < keys.length; i++)
        (at: keys[i], lanMbps: byTime[keys[i]]!.lan, wanMbps: byTime[keys[i]]!.wan),
    ];
  }

  Widget _buildIdentityBanner(BuildContext context, PlexServerIdentityInfo info) {
    final tk = tokens(context);
    final scheme = Theme.of(context).colorScheme;
    final chips = <String>[
      if (info.version.isNotEmpty) 'PMS ${info.version}',
      if (info.platform.isNotEmpty)
        info.platformVersion.isNotEmpty ? '${info.platform} (${info.platformVersion})' : info.platform,
      if (info.myPlexUsername != null && info.myPlexUsername!.isNotEmpty) info.myPlexUsername!,
      info.allowMediaDeletion ? 'Media Deletion Allowed' : 'Media Deletion Locked',
    ];
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: tk.surface,
        borderRadius: BorderRadius.circular(tk.radiusLg),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: 0.4)),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          AppIcon(Symbols.dns_rounded, color: scheme.primary, size: 22),
          Text(
            info.friendlyName,
            style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
          ),
          for (final chip in chips)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: scheme.secondaryContainer.withValues(alpha: 0.65),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                chip,
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: scheme.onSecondaryContainer),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildMetricCard(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String primaryLabel,
    required String secondaryLabel,
    required double progress,
    required List<double> primarySeries,
    required List<double> secondarySeries,
    required double maxY,
  }) {
    final tk = tokens(context);
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: tk.surface,
        borderRadius: BorderRadius.circular(tk.radiusLg),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              AppIcon(icon, size: 18, color: scheme.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(title, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 14)),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(primaryLabel, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
              Text(secondaryLabel, style: TextStyle(fontSize: 13, color: tk.textMuted)),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(value: progress.clamp(0.0, 1.0), minHeight: 6),
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: 44,
            width: double.infinity,
            child: CustomPaint(
              painter: _DualSparklinePainter(
                primary: primarySeries,
                secondary: secondarySeries,
                maxY: maxY,
                primaryColor: scheme.primary,
                secondaryColor: scheme.tertiary,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSessionCard(BuildContext context, PlexClient client, PlexActiveSession session) {
    final tk = tokens(context);
    final scheme = Theme.of(context).colorScheme;
    final Color badgeColor = session.isTranscoding
        ? ((session.transcodeHwDecoding || session.transcodeHwEncoding) ? Colors.amber.shade700 : Colors.deepOrange)
        : (session.isDirectStream ? Colors.teal : Colors.green.shade600);

    final stateIcon = switch (session.playerState) {
      'paused' => Symbols.pause_circle_rounded,
      'buffering' => Symbols.hourglass_top_rounded,
      _ => Symbols.play_circle_rounded,
    };

    final streamFacts = <String>[
      session.location.toUpperCase(),
      if (session.bandwidthKbps > 0) '${(session.bandwidthKbps / 1000.0).toStringAsFixed(1)} Mbps',
      if (session.resolution != null) session.resolution!,
      if (session.videoCodec != null) session.videoCodec!.toUpperCase(),
      if (session.audioCodec != null) session.audioCodec!.toUpperCase(),
      if (session.container != null) session.container!.toUpperCase(),
      if (session.isTranscoding && session.transcodeSpeed != null)
        'Speed ${session.transcodeSpeed!.toStringAsFixed(1)}×',
      if (session.transcodeHwDecodeTitle != null) 'Dec: ${session.transcodeHwDecodeTitle}',
      if (session.transcodeHwEncodeTitle != null) 'Enc: ${session.transcodeHwEncodeTitle}',
    ];

    final isTerminating = _busyActionKeys.contains('terminate:${session.sessionId}');

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: tk.surface,
        borderRadius: BorderRadius.circular(tk.radiusLg),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(8),
            child: OptimizedMediaImage(
              client: client,
              imagePath: session.thumb,
              imageType: session.type == 'track' ? ImageType.square : ImageType.poster,
              width: session.type == 'track' ? 68 : 54,
              height: session.type == 'track' ? 68 : 80,
              fallbackIcon: Symbols.movie_rounded,
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    AppIcon(stateIcon, size: 18, color: scheme.primary),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        session.displayTitle,
                        style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(
                        color: badgeColor.withValues(alpha: 0.18),
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: badgeColor.withValues(alpha: 0.6)),
                      ),
                      child: Text(
                        session.decisionSummaryLabel,
                        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w700, color: badgeColor),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  '${session.userTitle}  ·  ${session.playerTitle}'
                  '${session.playerPlatform.isNotEmpty ? ' (${session.playerPlatform})' : ''}'
                  '${session.playerRelayed ? ' · Relayed' : ''}',
                  style: TextStyle(fontSize: 13, color: tk.textMuted),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final fact in streamFacts)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                        decoration: BoxDecoration(
                          color: scheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(fact, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w500)),
                      ),
                  ],
                ),
                if (session.durationMs > 0) ...[
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: ClipRRect(
                          borderRadius: BorderRadius.circular(4),
                          child: LinearProgressIndicator(value: session.progressFraction, minHeight: 5),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Text(
                        '${formatDurationTimestamp(Duration(milliseconds: session.viewOffsetMs))} / '
                        '${formatDurationTimestamp(Duration(milliseconds: session.durationMs))}',
                        style: TextStyle(fontSize: 11, color: tk.textMuted),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: 8),
          IconButton(
            tooltip: 'Terminate stream',
            onPressed: isTerminating ? null : () => unawaited(_promptTerminateSession(session)),
            icon: AppIcon(Symbols.stop_circle_rounded, color: scheme.error),
          ),
        ],
      ),
    );
  }

  Widget _buildActivityCard(BuildContext context, PlexActivity activity) {
    final tk = tokens(context);
    final scheme = Theme.of(context).colorScheme;
    final busy = _busyActionKeys.contains('activity:${activity.uuid}');
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: tk.surface,
        borderRadius: BorderRadius.circular(tk.radiusMd),
      ),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(activity.title, style: const TextStyle(fontWeight: FontWeight.w600)),
                    ),
                    Text('${activity.progress}%', style: TextStyle(fontSize: 12, color: tk.textMuted)),
                  ],
                ),
                if (activity.subtitle != null && activity.subtitle!.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(activity.subtitle!, style: TextStyle(fontSize: 12, color: tk.textMuted)),
                ],
                const SizedBox(height: 6),
                ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: activity.progress > 0 ? (activity.progress / 100.0).clamp(0.0, 1.0) : null,
                    minHeight: 4,
                  ),
                ),
              ],
            ),
          ),
          if (activity.cancellable) ...[
            const SizedBox(width: 8),
            IconButton(
              tooltip: 'Cancel activity',
              onPressed: busy
                  ? null
                  : () => unawaited(
                      _runGuardedAction(
                        'activity:${activity.uuid}',
                        (client) => client.cancelActivity(activity.uuid),
                        successMessage: 'Cancelled ${activity.title}',
                        reloadOverview: true,
                      ),
                    ),
              icon: AppIcon(Symbols.cancel_rounded, color: scheme.error),
            ),
          ],
        ],
      ),
    );
  }

  // ── TAB 2: LIBRARIES & MAINTENANCE ─────────────────────────────────────────

  Widget _buildMaintenanceTab(BuildContext context, PlexClient client) {
    if (_isLoadingMaintenance && _libraries.isEmpty && _butlerTasks.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_maintenanceError != null && _libraries.isEmpty) {
      return _buildErrorRetry(_maintenanceError!, _loadMaintenance);
    }

    final tk = tokens(context);
    final scheme = Theme.of(context).colorScheme;

    return RefreshIndicator(
      onRefresh: _loadMaintenance,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _buildSectionHeader(
            context,
            icon: Symbols.video_library_rounded,
            title: 'Library Sections (${_libraries.length})',
            subtitle: 'Scan for new files, refresh metadata, analyze media streams, or empty trash',
          ),
          const SizedBox(height: 10),
          if (_libraries.isEmpty)
            _buildEmptyCard(context, 'No local library sections found.')
          else
            for (final lib in _libraries) ...[
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: tk.surface,
                  borderRadius: BorderRadius.circular(tk.radiusLg),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(lib.title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 15)),
                    const SizedBox(height: 10),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        FilledButton.tonalIcon(
                          onPressed: _busyActionKeys.contains('scan:${lib.id}')
                              ? null
                              : () => unawaited(
                                  _runGuardedAction(
                                    'scan:${lib.id}',
                                    (c) => c.scanLibrary(lib.id),
                                    successMessage: 'Started library scan for ${lib.title}',
                                    reloadOverview: true,
                                  ),
                                ),
                          icon: const AppIcon(Symbols.radar_rounded, size: 18),
                          label: const Text('Scan Files'),
                        ),
                        OutlinedButton.icon(
                          onPressed: _busyActionKeys.contains('refresh:${lib.id}')
                              ? null
                              : () => unawaited(
                                  _runGuardedAction(
                                    'refresh:${lib.id}',
                                    (c) => c.refreshLibraryMetadata(lib.id),
                                    successMessage: 'Started full metadata refresh for ${lib.title}',
                                    reloadOverview: true,
                                  ),
                                ),
                          icon: const AppIcon(Symbols.sync_rounded, size: 18),
                          label: const Text('Force Refresh Metadata'),
                        ),
                        OutlinedButton.icon(
                          onPressed: _busyActionKeys.contains('analyze:${lib.id}')
                              ? null
                              : () => unawaited(
                                  _runGuardedAction(
                                    'analyze:${lib.id}',
                                    (c) => c.analyzeLibrarySection(lib.id),
                                    successMessage: 'Started media analysis for ${lib.title}',
                                    reloadOverview: true,
                                  ),
                                ),
                          icon: const AppIcon(Symbols.analytics_rounded, size: 18),
                          label: const Text('Analyze Media'),
                        ),
                        OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(foregroundColor: scheme.error),
                          onPressed: _busyActionKeys.contains('trash:${lib.id}')
                              ? null
                              : () async {
                                  final ok = await showDeleteConfirmation(
                                    context,
                                    title: 'Empty Library Trash',
                                    message:
                                        'Permanently remove unavailable metadata items from "${lib.title}" trash?',
                                    confirmText: 'Empty Trash',
                                  );
                                  if (!ok || !mounted) return;
                                  await _runGuardedAction(
                                    'trash:${lib.id}',
                                    (c) => c.emptyLibraryTrash(lib.id),
                                    successMessage: 'Emptied trash for ${lib.title}',
                                  );
                                },
                          icon: AppIcon(Symbols.delete_sweep_rounded, size: 18, color: scheme.error),
                          label: const Text('Empty Trash'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 10),
            ],

          const SizedBox(height: 16),
          _buildSectionHeader(
            context,
            icon: Symbols.database_rounded,
            title: 'Server Database & Bundle Maintenance',
            subtitle: 'Vacuum SQLite indexes, prune orphaned metadata bundles, or flush photo caches',
          ),
          const SizedBox(height: 10),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: tk.surface,
              borderRadius: BorderRadius.circular(tk.radiusLg),
            ),
            child: Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                FilledButton.tonalIcon(
                  onPressed: _busyActionKeys.contains('db:optimize')
                      ? null
                      : () => unawaited(
                          _runGuardedAction(
                            'db:optimize',
                            (c) => c.optimizeServerDatabase(),
                            successMessage: 'Started database optimization',
                            reloadOverview: true,
                          ),
                        ),
                  icon: const AppIcon(Symbols.bolt_rounded, size: 18),
                  label: const Text('Optimize Database'),
                ),
                OutlinedButton.icon(
                  onPressed: _busyActionKeys.contains('db:bundles')
                      ? null
                      : () => unawaited(
                          _runGuardedAction(
                            'db:bundles',
                            (c) => c.cleanServerBundles(),
                            successMessage: 'Started bundle cleanup',
                            reloadOverview: true,
                          ),
                        ),
                  icon: const AppIcon(Symbols.cleaning_services_rounded, size: 18),
                  label: const Text('Clean Old Bundles'),
                ),
                OutlinedButton.icon(
                  onPressed: _busyActionKeys.contains('db:caches')
                      ? null
                      : () => unawaited(
                          _runGuardedAction(
                            'db:caches',
                            (c) => c.deleteLibraryCaches(),
                            successMessage: 'Cleared server caches',
                          ),
                        ),
                  icon: const AppIcon(Symbols.layers_clear_rounded, size: 18),
                  label: const Text('Clear Server Caches'),
                ),
                OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(foregroundColor: scheme.error),
                  onPressed: _busyActionKeys.contains('butler:stop_all')
                      ? null
                      : () => unawaited(
                          _runGuardedAction(
                            'butler:stop_all',
                            (c) => c.stopAllButlerTasks(),
                            successMessage: 'Stopped active Butler tasks',
                            reloadOverview: true,
                          ),
                        ),
                  icon: AppIcon(Symbols.stop_rounded, size: 18, color: scheme.error),
                  label: const Text('Stop Active Butler Tasks'),
                ),
              ],
            ),
          ),

          if (_butlerTasks.isNotEmpty) ...[
            const SizedBox(height: 20),
            _buildSectionHeader(
              context,
              icon: Symbols.schedule_rounded,
              title: 'Scheduled Butler Tasks (${_butlerTasks.length})',
              subtitle: 'Run individual PMS maintenance tasks on demand',
            ),
            const SizedBox(height: 10),
            for (final task in _butlerTasks) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                decoration: BoxDecoration(
                  color: tk.surface,
                  borderRadius: BorderRadius.circular(tk.radiusMd),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(task.title, style: const TextStyle(fontWeight: FontWeight.w600)),
                              ),
                              if (task.intervalDays > 0) ...[
                                const SizedBox(width: 8),
                                Text(
                                  'Every ${task.intervalDays}d',
                                  style: TextStyle(fontSize: 11, color: tk.textMuted),
                                ),
                              ],
                            ],
                          ),
                          if (task.description.isNotEmpty) ...[
                            const SizedBox(height: 2),
                            Text(task.description, style: TextStyle(fontSize: 12, color: tk.textMuted)),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    FilledButton.tonal(
                      onPressed: _busyActionKeys.contains('butler:${task.name}')
                          ? null
                          : () => unawaited(
                              _runGuardedAction(
                                'butler:${task.name}',
                                (c) => c.startButlerTask(task.name),
                                successMessage: 'Triggered ${task.title}',
                                reloadOverview: true,
                              ),
                            ),
                      child: const Text('Run Now'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
          ],
        ],
      ),
    );
  }

  // ── TAB 3: SERVER SETTINGS (/:/prefs) ──────────────────────────────────────

  Widget _buildPreferencesTab(BuildContext context, PlexClient client) {
    if (_isLoadingPrefs && _prefs.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_prefsError != null && _prefs.isEmpty) {
      return _buildErrorRetry(_prefsError!, _loadPreferences);
    }

    final groups = <String>{for (final p in _prefs) p.group}.toList()..sort();
    final query = _prefSearchQuery.trim().toLowerCase();
    final filtered = _prefs.where((p) {
      if (!_showAdvancedPrefs && p.advanced && query.isEmpty && _selectedPrefGroup != 'modified') {
        return false;
      }
      if (_selectedPrefGroup == 'modified' && !p.isModified) return false;
      if (_selectedPrefGroup != 'all' && _selectedPrefGroup != 'modified' && p.group != _selectedPrefGroup) {
        return false;
      }
      if (query.isNotEmpty) {
        final hay = '${p.id} ${p.label} ${p.summary} ${p.group}'.toLowerCase();
        if (!hay.contains(query)) return false;
      }
      return true;
    }).toList();

    final modifiedCount = _prefs.where((p) => p.isModified).length;

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _prefSearchController,
                      decoration: InputDecoration(
                        isDense: true,
                        prefixIcon: const AppIcon(Symbols.search_rounded, size: 18),
                        hintText: 'Search ${_prefs.length} server settings (transcoder, network, butler, dlna...)',
                        suffixIcon: _prefSearchQuery.isEmpty
                            ? null
                            : IconButton(
                                icon: const AppIcon(Symbols.clear_rounded, size: 18),
                                onPressed: () {
                                  _prefSearchController.clear();
                                  setState(() => _prefSearchQuery = '');
                                },
                              ),
                        border: const OutlineInputBorder(),
                      ),
                      onChanged: (val) => setState(() => _prefSearchQuery = val),
                    ),
                  ),
                  const SizedBox(width: 12),
                  FilterChip(
                    label: const Text('Show Advanced'),
                    selected: _showAdvancedPrefs,
                    onSelected: (val) => setState(() => _showAdvancedPrefs = val),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    ChoiceChip(
                      label: Text('All (${_prefs.length})'),
                      selected: _selectedPrefGroup == 'all',
                      onSelected: (_) => setState(() => _selectedPrefGroup = 'all'),
                    ),
                    const SizedBox(width: 6),
                    ChoiceChip(
                      label: Text('Modified ($modifiedCount)'),
                      selected: _selectedPrefGroup == 'modified',
                      onSelected: (_) => setState(() => _selectedPrefGroup = 'modified'),
                    ),
                    for (final g in groups) ...[
                      const SizedBox(width: 6),
                      ChoiceChip(
                        label: Text(g),
                        selected: _selectedPrefGroup == g,
                        onSelected: (_) => setState(() => _selectedPrefGroup = g),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: filtered.isEmpty
              ? Center(child: Text('No server preferences match the current filter.'))
              : ListView.separated(
                  padding: const EdgeInsets.all(16),
                  itemCount: filtered.length,
                  separatorBuilder: (_, _) => const SizedBox(height: 8),
                  itemBuilder: (context, index) => _buildPreferenceTile(context, filtered[index]),
                ),
        ),
      ],
    );
  }

  Widget _buildPreferenceTile(BuildContext context, PlexServerPref pref) {
    final tk = tokens(context);
    final scheme = Theme.of(context).colorScheme;
    final saving = _savingPrefIds.contains(pref.id);

    Widget control;
    if (pref.isBool) {
      control = Switch(
        value: pref.boolValue,
        onChanged: saving ? null : (val) => unawaited(_savePreferenceValue(pref, val ? 'true' : 'false')),
      );
    } else if (pref.enumOptions.isNotEmpty) {
      final hasCurrent = pref.enumOptions.any((o) => o.value == pref.value);
      control = DropdownButton<String>(
        value: hasCurrent ? pref.value : null,
        hint: Text(pref.value),
        items: [
          for (final opt in pref.enumOptions)
            DropdownMenuItem(value: opt.value, child: Text(opt.label)),
        ],
        onChanged: saving
            ? null
            : (next) {
                if (next != null) unawaited(_savePreferenceValue(pref, next));
              },
      );
    } else {
      control = OutlinedButton(
        onPressed: saving ? null : () => unawaited(_promptEditScalarPref(pref)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 180),
          child: Text(
            pref.value.isEmpty ? '(empty)' : pref.value,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      decoration: BoxDecoration(
        color: tk.surface,
        borderRadius: BorderRadius.circular(tk.radiusMd),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(pref.label, style: const TextStyle(fontWeight: FontWeight.w600)),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                      decoration: BoxDecoration(
                        color: scheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(4),
                      ),
                      child: Text(pref.group, style: TextStyle(fontSize: 10, color: tk.textMuted)),
                    ),
                    if (pref.advanced)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                        decoration: BoxDecoration(
                          color: scheme.tertiaryContainer.withValues(alpha: 0.6),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          'advanced',
                          style: TextStyle(fontSize: 10, color: scheme.onTertiaryContainer),
                        ),
                      ),
                    if (pref.isModified)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                        decoration: BoxDecoration(
                          color: scheme.primaryContainer,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          'modified',
                          style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: scheme.onPrimaryContainer),
                        ),
                      ),
                  ],
                ),
                if (pref.summary.isNotEmpty) ...[
                  const SizedBox(height: 3),
                  Text(pref.summary, style: TextStyle(fontSize: 12, color: tk.textMuted)),
                ],
                const SizedBox(height: 2),
                Text(pref.id, style: TextStyle(fontSize: 11, fontFamily: 'monospace', color: tk.textMuted)),
              ],
            ),
          ),
          if (pref.isModified)
            IconButton(
              tooltip: 'Reset to default (${pref.defaultValue})',
              onPressed: saving ? null : () => unawaited(_savePreferenceValue(pref, pref.defaultValue)),
              icon: const AppIcon(Symbols.restart_alt_rounded, size: 18),
            ),
          const SizedBox(width: 6),
          control,
        ],
      ),
    );
  }

  Widget _buildSectionHeader(
    BuildContext context, {
    required IconData icon,
    required String title,
    required String subtitle,
  }) {
    final tk = tokens(context);
    final scheme = Theme.of(context).colorScheme;
    return Row(
      children: [
        AppIcon(icon, color: scheme.primary, size: 20),
        const SizedBox(width: 8),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold)),
              Text(subtitle, style: TextStyle(fontSize: 12, color: tk.textMuted)),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildEmptyCard(BuildContext context, String text) {
    final tk = tokens(context);
    return Container(
      padding: const EdgeInsets.all(20),
      decoration: BoxDecoration(
        color: tk.surface,
        borderRadius: BorderRadius.circular(tk.radiusMd),
      ),
      child: Center(child: Text(text, style: TextStyle(color: tk.textMuted))),
    );
  }

  Widget _buildErrorRetry(String error, VoidCallback onRetry) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(error, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: onRetry,
              icon: const AppIcon(Symbols.refresh_rounded, size: 18),
              label: const Text('Retry'),
            ),
          ],
        ),
      ),
    );
  }
}

class _DualSparklinePainter extends CustomPainter {
  final List<double> primary;
  final List<double> secondary;
  final double maxY;
  final Color primaryColor;
  final Color secondaryColor;

  const _DualSparklinePainter({
    required this.primary,
    required this.secondary,
    required this.maxY,
    required this.primaryColor,
    required this.secondaryColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0 || maxY <= 0) return;
    _drawSeries(canvas, size, primary, primaryColor, fillAlpha: 0.16, strokeWidth: 2.0);
    _drawSeries(canvas, size, secondary, secondaryColor, fillAlpha: 0.0, strokeWidth: 1.5);
  }

  void _drawSeries(
    Canvas canvas,
    Size size,
    List<double> values,
    Color color, {
    required double fillAlpha,
    required double strokeWidth,
  }) {
    if (values.length < 2) return;
    final path = Path();
    final stepX = size.width / (values.length - 1);
    for (var i = 0; i < values.length; i++) {
      final x = i * stepX;
      final norm = (values[i] / maxY).clamp(0.0, 1.0);
      final y = size.height - norm * (size.height - 2) - 1;
      if (i == 0) {
        path.moveTo(x, y);
      } else {
        path.lineTo(x, y);
      }
    }
    if (fillAlpha > 0) {
      final fillPath = Path.from(path)
        ..lineTo(size.width, size.height)
        ..lineTo(0, size.height)
        ..close();
      canvas.drawPath(fillPath, Paint()..color = color.withValues(alpha: fillAlpha));
    }
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(covariant _DualSparklinePainter old) {
    return old.primary != primary ||
        old.secondary != secondary ||
        old.maxY != maxY ||
        old.primaryColor != primaryColor ||
        old.secondaryColor != secondaryColor;
  }
}
