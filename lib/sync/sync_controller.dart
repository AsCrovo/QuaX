import 'dart:async';
import 'dart:ui' show AppLifecycleState;

import 'package:flutter_triple/flutter_triple.dart';
import 'package:logging/logging.dart';
import 'package:pref/pref.dart';
import 'package:quax/client/accounts.dart';
import 'package:quax/client/client.dart';
import 'package:quax/constants.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/profile/profile_model.dart';
import 'package:quax/sync/sync_api_router.dart';
import 'package:quax/sync/sync_archive_store.dart';
import 'package:quax/sync/sync_backfill_service.dart';
import 'package:quax/sync/sync_backfill_store.dart';
import 'package:quax/sync/sync_client.dart';
import 'package:quax/sync/sync_collector_service.dart';
import 'package:quax/sync/sync_config.dart';
import 'package:quax/sync/sync_config_service.dart';
import 'package:quax/sync/sync_foreground_service.dart';
import 'package:quax/sync/sync_http_server.dart';
import 'package:quax/sync/sync_models.dart';
import 'package:quax/sync/sync_relay_tunnel.dart';

/// Immutable UI snapshot exposed by [SyncController].
class SyncControllerState {
  final SyncRole role;
  final SyncSettingsData settings;
  final bool serverRunning;
  final bool serverBusy;
  final SyncCollectorStatus collectorStatus;
  final SyncTunnelState tunnelState;
  final String? tunnelError;
  final int tunnelAttempt;
  final DateTime? tunnelLastConnectedAt;
  final DateTime? tunnelLastReceivedAt;
  final List<String> lanAddresses;
  final int totalRows;
  final int collectedToday;
  final int chunkCount;
  final int gapCount;
  final bool ignoringBatteryOptimizations;

  final bool syncing;
  final bool configBusy;
  final DateTime? lastSyncAt;
  final int lastSyncAdded;
  final SyncRouteInfo? lastSyncRoute;
  final String? lastSyncError;
  final bool lastSyncTruncated;
  final int lastSyncGaps;
  final int lastSyncUnmatchedChunks;
  final String? serverAlertCode;
  final String? serverAlertMessage;
  final SyncClientStatus? lastServerStatus;

  const SyncControllerState({
    this.role = SyncRole.standalone,
    this.settings = const SyncSettingsData(),
    this.serverRunning = false,
    this.serverBusy = false,
    this.collectorStatus = const SyncCollectorStatus(),
    this.tunnelState = SyncTunnelState.disconnected,
    this.tunnelError,
    this.tunnelAttempt = 0,
    this.tunnelLastConnectedAt,
    this.tunnelLastReceivedAt,
    this.lanAddresses = const [],
    this.totalRows = 0,
    this.collectedToday = 0,
    this.chunkCount = 0,
    this.gapCount = 0,
    this.ignoringBatteryOptimizations = true,
    this.syncing = false,
    this.configBusy = false,
    this.lastSyncAt,
    this.lastSyncAdded = 0,
    this.lastSyncRoute,
    this.lastSyncError,
    this.lastSyncTruncated = false,
    this.lastSyncGaps = 0,
    this.lastSyncUnmatchedChunks = 0,
    this.serverAlertCode,
    this.serverAlertMessage,
    this.lastServerStatus,
  });

  SyncControllerState copyWith({
    SyncRole? role,
    SyncSettingsData? settings,
    bool? serverRunning,
    bool? serverBusy,
    SyncCollectorStatus? collectorStatus,
    SyncTunnelState? tunnelState,
    String? tunnelError,
    bool clearTunnelError = false,
    int? tunnelAttempt,
    DateTime? tunnelLastConnectedAt,
    DateTime? tunnelLastReceivedAt,
    List<String>? lanAddresses,
    int? totalRows,
    int? collectedToday,
    int? chunkCount,
    int? gapCount,
    bool? ignoringBatteryOptimizations,
    bool? syncing,
    bool? configBusy,
    DateTime? lastSyncAt,
    int? lastSyncAdded,
    SyncRouteInfo? lastSyncRoute,
    String? lastSyncError,
    bool clearLastSyncError = false,
    bool? lastSyncTruncated,
    int? lastSyncGaps,
    int? lastSyncUnmatchedChunks,
    String? serverAlertCode,
    String? serverAlertMessage,
    bool clearServerAlert = false,
    SyncClientStatus? lastServerStatus,
  }) => SyncControllerState(
    role: role ?? this.role,
    settings: settings ?? this.settings,
    serverRunning: serverRunning ?? this.serverRunning,
    serverBusy: serverBusy ?? this.serverBusy,
    collectorStatus: collectorStatus ?? this.collectorStatus,
    tunnelState: tunnelState ?? this.tunnelState,
    tunnelError: clearTunnelError ? null : (tunnelError ?? this.tunnelError),
    tunnelAttempt: tunnelAttempt ?? this.tunnelAttempt,
    tunnelLastConnectedAt: tunnelLastConnectedAt ?? this.tunnelLastConnectedAt,
    tunnelLastReceivedAt: tunnelLastReceivedAt ?? this.tunnelLastReceivedAt,
    lanAddresses: lanAddresses ?? this.lanAddresses,
    totalRows: totalRows ?? this.totalRows,
    collectedToday: collectedToday ?? this.collectedToday,
    chunkCount: chunkCount ?? this.chunkCount,
    gapCount: gapCount ?? this.gapCount,
    ignoringBatteryOptimizations: ignoringBatteryOptimizations ?? this.ignoringBatteryOptimizations,
    syncing: syncing ?? this.syncing,
    configBusy: configBusy ?? this.configBusy,
    lastSyncAt: lastSyncAt ?? this.lastSyncAt,
    lastSyncAdded: lastSyncAdded ?? this.lastSyncAdded,
    lastSyncRoute: lastSyncRoute ?? this.lastSyncRoute,
    lastSyncError: clearLastSyncError ? null : (lastSyncError ?? this.lastSyncError),
    lastSyncTruncated: lastSyncTruncated ?? this.lastSyncTruncated,
    lastSyncGaps: lastSyncGaps ?? this.lastSyncGaps,
    lastSyncUnmatchedChunks: lastSyncUnmatchedChunks ?? this.lastSyncUnmatchedChunks,
    serverAlertCode: clearServerAlert ? null : (serverAlertCode ?? this.serverAlertCode),
    serverAlertMessage: clearServerAlert ? null : (serverAlertMessage ?? this.serverAlertMessage),
    lastServerStatus: lastServerStatus ?? this.lastServerStatus,
  );
}

/// Coordinates standalone / collector-server / primary-client modes across the entire app.
class SyncController extends Store<SyncControllerState> {
  static final _log = Logger('SyncController');
  static const Duration defaultAutoSyncThrottle = Duration(seconds: 30);

  final BasePrefService prefs;
  final FeedCache feedCache;
  final SyncArchiveStore archive;
  final SyncBackfillStore? backfillStore;
  final SyncConfigBackend configBackend;
  final SyncForegroundServiceBridge foregroundService;
  final Future<void> Function()? onConfigPulled;
  final Future<Set<String>> Function()? loadLiveChunkHashes;
  final bool Function() _hasLocalAccount;
  final String appVersion;
  final Duration autoSyncThrottle;
  final DateTime Function() _now;
  final SyncClient Function(SyncSettingsData settings) _clientFactory;
  final SyncRelayTunnelClient Function(
    Uri uri,
    String token,
    SyncApiRouter router,
    void Function(SyncTunnelState state, String? error) onStateChanged,
  )
  _tunnelFactory;

  final _syncCompleted = StreamController<SyncRunResult>.broadcast();

  SyncHttpServer? _httpServer;
  SyncCollectorService? _collector;
  SyncBackfillService? _backfillService;
  SyncRelayTunnelClient? _tunnel;
  SyncClient? _client;
  Future<SyncRunResult?>? _activeSync;
  bool _destroyed = false;

  SyncController({
    required this.prefs,
    required this.feedCache,
    required this.archive,
    this.backfillStore,
    required this.configBackend,
    this.foregroundService = const SyncForegroundServiceBridge(),
    this.onConfigPulled,
    this.loadLiveChunkHashes,
    bool Function()? hasLocalAccount,
    this.appVersion = '5.4.0',
    this.autoSyncThrottle = defaultAutoSyncThrottle,
    DateTime Function()? now,
    SyncClient Function(SyncSettingsData settings)? clientFactory,
    SyncRelayTunnelClient Function(
      Uri uri,
      String token,
      SyncApiRouter router,
      void Function(SyncTunnelState state, String? error) onStateChanged,
    )?
    tunnelFactory,
  }) : _hasLocalAccount = hasLocalAccount ?? (() => knownAccounts.isNotEmpty),
       _now = now ?? DateTime.now,
       _clientFactory = clientFactory ?? _defaultClientFactory,
       _tunnelFactory = tunnelFactory ?? _defaultTunnelFactory,
       super(_initialState(prefs)) {
    if (state.settings.hasClientConfig) {
      _client = _clientFactory(state.settings);
    }
  }

  static SyncRelayTunnelClient _defaultTunnelFactory(
    Uri uri,
    String token,
    SyncApiRouter router,
    void Function(SyncTunnelState state, String? error) onStateChanged,
  ) => SyncRelayTunnelClient(
    relayUri: uri,
    relayToken: token,
    router: router,
    onStateChanged: onStateChanged,
  );

  static SyncControllerState _initialState(BasePrefService prefs) {
    final settings = SyncSettingsData.fromPrefs(prefs);
    return SyncControllerState(role: settings.role, settings: settings);
  }

  static SyncClient _defaultClientFactory(SyncSettingsData settings) => SyncClient(
    lanUrl: settings.clientLanUrl,
    remoteUrl: settings.clientRemoteUrl,
    bearerToken: settings.clientToken,
  );

  /// Fires after every successful incremental sync so mounted feeds rebuild preserving position.
  Stream<SyncRunResult> get syncCompleted => _syncCompleted.stream;

  SyncRole get role => state.role;

  bool get isStandalone => state.role == SyncRole.standalone;

  bool get isServerMode => state.role == SyncRole.server;

  bool get isClientMode => state.role == SyncRole.client;

  /// Whether details, profiles, and online day browse should route through the collector read-only proxy.
  bool get shouldUseProxy => shouldUseSyncProxy(
    role: state.role,
    preferProxy: state.settings.clientPreferProxy,
    hasLocalAccount: _hasLocalAccount(),
  );

  /// Initializes background services according to the persisted role. Zero overhead in standalone mode.
  Future<void> initializeOnLaunch() async {
    final settings = SyncSettingsData.fromPrefs(prefs);
    update(state.copyWith(role: settings.role, settings: settings));
    if (settings.role == SyncRole.server) {
      await startServer();
    } else if (settings.role == SyncRole.client) {
      _rebuildClient(settings);
      if (settings.clientAutoSync && settings.hasClientConfig) {
        unawaited(syncNow(respectThrottle: true));
      }
    }
  }

  /// Switches the operating mode cleanly, stopping any services from the previous role.
  Future<void> setRole(SyncRole nextRole) async {
    if (nextRole == state.role) return;
    await prefs.set<String>(optionSyncRole, nextRole.name);
    if (nextRole != SyncRole.server) {
      await stopServer();
    }
    final settings = SyncSettingsData.fromPrefs(prefs);
    _rebuildClient(settings);
    update(
      state.copyWith(
        role: nextRole,
        settings: settings,
        clearLastSyncError: true,
        clearServerAlert: true,
      ),
    );
    if (nextRole == SyncRole.server) {
      await refreshServerDiagnostics();
    }
  }

  /// Reloads preferences from [prefs] and updates the in-memory [SyncClient] instance.
  SyncSettingsData reloadSettings() {
    final settings = SyncSettingsData.fromPrefs(prefs);
    _rebuildClient(settings);
    update(state.copyWith(role: settings.role, settings: settings));
    return settings;
  }

  /// Saves collector server configuration fields to [prefs].
  Future<void> saveServerSettings({
    required int port,
    required String token,
    required int requestIntervalSeconds,
    required int roundIntervalMinutes,
    required int quietStartHour,
    required int quietEndHour,
    required SyncQuietSetting quietSetting,
    required int retentionDays,
    required bool autoStart,
    required bool relayEnabled,
    required String relayUrl,
  }) async {
    final safeToken = token.trim().isEmpty ? generateSyncToken() : token.trim();
    await prefs.set<int>(optionSyncServerPort, port.clamp(1024, 65535));
    await prefs.set<String>(optionSyncServerToken, safeToken);
    await prefs.set<int>(
      optionSyncServerRequestIntervalSeconds,
      requestIntervalSeconds.clamp(
        SyncCollectorConfig.minAllowedRequestIntervalSeconds,
        SyncCollectorConfig.maxAllowedRequestIntervalSeconds,
      ),
    );
    await prefs.set<int>(
      optionSyncServerRoundIntervalMinutes,
      roundIntervalMinutes.clamp(
        SyncCollectorConfig.minAllowedRoundIntervalMinutes,
        SyncCollectorConfig.maxAllowedRoundIntervalMinutes,
      ),
    );
    await prefs.set<int>(optionSyncServerQuietStartHour, quietStartHour.clamp(0, 23));
    await prefs.set<int>(optionSyncServerQuietEndHour, quietEndHour.clamp(0, 23));
    await prefs.set<String>(optionSyncServerQuietMode, quietSetting.name);
    await prefs.set<int>(optionSyncServerRetentionDays, retentionDays.clamp(1, 365));
    await prefs.set<bool>(optionSyncServerAutoStart, autoStart);
    await prefs.set<bool>(optionSyncServerRelayEnabled, relayEnabled);
    await prefs.set<String>(optionSyncServerRelayUrl, relayUrl.trim());
    await foregroundService.setAutoStart(autoStart);
    reloadSettings();
    if (state.serverRunning) {
      await restartServer();
    }
  }

  /// Generates and stores a fresh 32-byte hex Bearer token for the collector server.
  Future<String> regenerateServerToken() async {
    final token = generateSyncToken();
    await prefs.set<String>(optionSyncServerToken, token);
    reloadSettings();
    if (state.serverRunning) {
      await restartServer();
    }
    return token;
  }

  /// Saves client connection settings to [prefs] and rebuilds [SyncClient].
  Future<void> saveClientSettings({
    required String lanUrl,
    required String remoteUrl,
    required String token,
    required bool autoSync,
    required bool preferProxy,
  }) async {
    await prefs.set<String>(optionSyncClientLanUrl, normalizeSyncBaseUrl(lanUrl));
    await prefs.set<String>(optionSyncClientRemoteUrl, normalizeSyncBaseUrl(remoteUrl));
    await prefs.set<String>(optionSyncClientToken, token.trim());
    await prefs.set<bool>(optionSyncClientAutoSync, autoSync);
    await prefs.set<bool>(optionSyncClientPreferProxy, preferProxy);
    reloadSettings();
  }

  /// Imports a JSON or Base64 pairing bundle into client settings and switches to client mode.
  Future<SyncPairingPayload> importPairingPayload(String raw) async {
    final parsed = SyncPairingPayload.parse(raw);
    await prefs.set<String>(optionSyncClientLanUrl, parsed.lanUrl);
    await prefs.set<String>(optionSyncClientRemoteUrl, parsed.remoteUrl);
    await prefs.set<String>(optionSyncClientToken, parsed.token);
    if (state.role != SyncRole.client) {
      await setRole(SyncRole.client);
    } else {
      reloadSettings();
    }
    return parsed;
  }

  /// Builds the exportable pairing payload for the primary phone.
  Future<SyncPairingPayload> buildPairingPayload() async {
    var settings = reloadSettings();
    if (settings.serverToken.isEmpty) {
      await regenerateServerToken();
      settings = reloadSettings();
    }
    final ips = await discoverLocalIpv4Addresses();
    update(state.copyWith(lanAddresses: ips));
    final lanUrl = ips.isEmpty ? '' : 'http://${ips.first}:${settings.serverPort}';
    final remoteUrl = settings.relayEnabled && settings.relayUrl.isNotEmpty
        ? deriveRemoteBaseUrlFromRelayUrl(settings.relayUrl)
        : '';
    return SyncPairingPayload(lanUrl: lanUrl, remoteUrl: remoteUrl, token: settings.serverToken);
  }

  /// Starts HTTP server, collector loop, optional WS relay tunnel, and Android foreground service.
  Future<void> startServer() async {
    if (state.serverRunning || state.serverBusy) return;
    update(state.copyWith(serverBusy: true));
    try {
      var settings = SyncSettingsData.fromPrefs(prefs);
      if (settings.serverToken.isEmpty) {
        await prefs.set<String>(optionSyncServerToken, generateSyncToken());
        settings = SyncSettingsData.fromPrefs(prefs);
      }
      final retention = SyncRetentionPolicy(maxAge: Duration(days: settings.retentionDays));
      final collector = SyncCollectorService.live(
        archive: archive,
        config: settings.toCollectorConfig(),
        retentionPolicy: retention,
        onStatusChanged: _onCollectorStatus,
      );
      _collector = collector;

      final taskStore = backfillStore;
      SyncBackfillService? backfillService;
      if (taskStore != null) {
        await taskStore.resetInterruptedRunningTasks();
        backfillService = SyncBackfillService.live(
          store: taskStore,
          archive: archive,
          collector: collector,
          feedCache: feedCache,
        );
        collector.backfillStep = backfillService.runNextUnit;
      }
      _backfillService = backfillService;

      final router = SyncApiRouter(
        bearerToken: settings.serverToken,
        archive: archive,
        backfillStore: taskStore,
        configBackend: configBackend,
        appVersion: appVersion,
        statusProvider: () => _collector?.status ?? const SyncCollectorStatus(),
        tunnelStatusProvider: () =>
            _tunnel?.toStatusJson() ?? const {'state': 'disconnected', 'connected': false},
        estimateBackfillUnits: backfillService == null ? null : backfillService.estimateTotalUnits,
        onBackfillTaskChanged: (_) => _collector?.wakeNow(),
      );

      final server = SyncHttpServer(router: router, port: settings.serverPort);
      await server.start();
      _httpServer = server;

      if (settings.relayEnabled && settings.relayUrl.isNotEmpty) {
        final uri = Uri.tryParse(settings.relayUrl);
        if (uri != null && (uri.scheme == 'ws' || uri.scheme == 'wss')) {
          final tunnel = _tunnelFactory(uri, settings.serverToken, router, _onTunnelState);
          _tunnel = tunnel;
          unawaited(tunnel.start());
        }
      }

      foregroundService.setOnNetworkAvailable(notifyNetworkAvailable);
      try {
        final started = await foregroundService.startService(
          title: 'QuaX Mod Sync Collector',
          text: _formatNotificationText(
            collector.status,
            _tunnel?.state ?? SyncTunnelState.disconnected,
            tunnelAttempt: _tunnel?.reconnectAttempt ?? 0,
          ),
          autoStart: settings.serverAutoStart,
        );
        if (!started) {
          _log.warning('SyncForegroundService did not report running state');
        }
      } catch (error, stackTrace) {
        _log.warning('Failed to start SyncForegroundService', error, stackTrace);
      }
      unawaited(archiveCachedFirstPages());
      unawaited(collector.start());

      final activeTunnel = _tunnel;
      update(
        state.copyWith(
          settings: settings,
          serverRunning: true,
          serverBusy: false,
          collectorStatus: collector.status,
          tunnelState: activeTunnel?.state ?? SyncTunnelState.disconnected,
          tunnelError: activeTunnel?.lastError,
          clearTunnelError: activeTunnel == null || activeTunnel.lastError == null,
          tunnelAttempt: activeTunnel?.reconnectAttempt ?? 0,
          tunnelLastConnectedAt: activeTunnel?.lastConnectedAt,
          tunnelLastReceivedAt: activeTunnel?.lastReceivedAt,
        ),
      );
      await refreshServerDiagnostics();
    } catch (error, stackTrace) {
      _log.severe('Failed to start sync server', error, stackTrace);
      await stopServer();
      rethrow;
    } finally {
      if (!_destroyed && state.serverBusy) {
        update(state.copyWith(serverBusy: false));
      }
    }
  }

  /// Gracefully stops collector, HTTP server, WS relay tunnel, and Android foreground service.
  Future<void> stopServer() async {
    final collector = _collector;
    _collector = null;
    _backfillService = null;
    final tunnel = _tunnel;
    _tunnel = null;
    final server = _httpServer;
    _httpServer = null;

    if (collector != null) await collector.stop();
    if (tunnel != null) await tunnel.stop();
    if (server != null) await server.stop();
    foregroundService.setOnNetworkAvailable(null);
    await foregroundService.stopService();

    if (!_destroyed) {
      update(
        state.copyWith(
          serverRunning: false,
          serverBusy: false,
          tunnelState: SyncTunnelState.stopped,
          tunnelAttempt: 0,
          clearTunnelError: true,
        ),
      );
    }
  }

  Future<void> restartServer() async {
    await stopServer();
    if (state.role == SyncRole.server) {
      await startServer();
    }
  }

  /// Keeps the collector server and relay tunnel alive across background transitions, and
  /// wakes/probes the tunnel immediately when returning to the foreground.
  void onAppLifecycleChanged(AppLifecycleState lifecycleState) {
    if (_destroyed || !isServerMode || !state.serverRunning) return;
    if (lifecycleState == AppLifecycleState.resumed) {
      _tunnel?.triggerReconnectNow();
    }
  }

  /// Called when Android reports that network connectivity has returned.
  void notifyNetworkAvailable() {
    if (_destroyed || !isServerMode || !state.serverRunning) return;
    _tunnel?.triggerReconnectNow();
  }

  /// Immediately triggers a relay tunnel reconnect (resetting backoff) when in server mode.
  void reconnectTunnelNow({bool force = false}) {
    if (_destroyed || !isServerMode || !state.serverRunning) return;
    _tunnel?.triggerReconnectNow(force: force);
  }

  /// Archives a first page fetched by the server device's foreground/manual refresh into `sync_post_archive`
  /// so the primary reader immediately sees posts the collector UI already displays.
  /// Advances `sync_chunk_state.newest_post_id` only when there is no prior watermark or when the page overlaps it,
  /// ensuring gaps remain visible for collector backfill.
  Future<int> archiveFetchedFirstPage(String chunkHash, TweetStatus page) async {
    if (_destroyed || !isServerMode || page.chains.isEmpty) return 0;
    try {
      final now = _now();
      final inserted = await archive.appendChains(chunkHash, page.chains, collectedAt: now);
      final previous = await archive.getChunkState(chunkHash);
      final prevWatermark = previous?.newestPostId;
      if (prevWatermark == null || syncPageContainsPost(page.chains, prevWatermark)) {
        await archive.updateChunkState(
          chunkHash: chunkHash,
          lastPolledAt: now,
          lastAttemptedAt: now,
          newestPostId: newestPage1WatermarkOf(page.chains),
          clearError: true,
          hasGap: false,
        );
      }
      if (inserted > 0 && !_destroyed) {
        await refreshServerDiagnostics();
      }
      return inserted;
    } catch (error, stackTrace) {
      _log.warning('Failed archiving foreground page for chunk $chunkHash', error, stackTrace);
      return 0;
    }
  }

  /// Seeds newer page-0 chains from the server device's local `feed_group_chunk` cache into `sync_post_archive`
  /// with zero X API calls so posts already visible on the collector UI become immediately syncable.
  Future<int> archiveCachedFirstPages() async {
    if (_destroyed || !isServerMode) return 0;
    try {
      final liveHashes = await _resolveLiveChunkHashes();
      if (liveHashes.isEmpty) return 0;
      final cached = await feedCache.cachedPagesByChunk(liveHashes);
      final times = await feedCache.refreshTimes();
      var totalInserted = 0;
      for (final hash in liveHashes) {
        final pages = cached[hash];
        if (pages == null || pages.isEmpty || pages.first.chains.isEmpty) continue;
        final page0 = pages.first.chains;
        final latestArchivedMs = await archive.latestCreatedAtForChunk(hash);
        final toArchive = latestArchivedMs == null
            ? page0
            : page0.where((chain) {
                final ts = newestCreatedAtOf(chain)?.toUtc().millisecondsSinceEpoch;
                return ts == null || ts >= latestArchivedMs;
              }).toList();
        final cachedRefreshedAt = times[hash]?.refreshedAt;
        final collectedAt = cachedRefreshedAt ?? _now();
        if (toArchive.isNotEmpty) {
          totalInserted += await archive.appendChains(hash, toArchive, collectedAt: collectedAt);
        }
        final previous = await archive.getChunkState(hash);
        if (previous == null) {
          await archive.updateChunkState(
            chunkHash: hash,
            lastPolledAt: collectedAt,
            lastAttemptedAt: collectedAt,
            newestPostId: newestPage1WatermarkOf(page0),
            clearError: true,
            hasGap: false,
          );
        } else if (previous.newestPostId == null ||
            syncPageContainsPost(page0, previous.newestPostId!)) {
          final prevPolled = previous.lastPolledAt;
          if (cachedRefreshedAt != null && (prevPolled == null || cachedRefreshedAt.isAfter(prevPolled))) {
            await archive.updateChunkState(
              chunkHash: hash,
              lastPolledAt: cachedRefreshedAt,
              lastAttemptedAt: cachedRefreshedAt,
              newestPostId: newestPage1WatermarkOf(page0),
              clearError: true,
              hasGap: false,
            );
          }
        }
      }
      if (totalInserted > 0 && !_destroyed) {
        await refreshServerDiagnostics();
      }
      return totalInserted;
    } catch (error, stackTrace) {
      _log.warning('Failed seeding archive from local feed cache', error, stackTrace);
      return 0;
    }
  }

  /// Runs a single serial collector pass immediately under a temporary WakeLock.
  Future<void> collectNow() async {
    if (isServerMode && state.serverRunning) {
      _tunnel?.triggerReconnectNow();
    }
    final collector = _collector;
    if (collector == null) return;
    await foregroundService.acquireWakeLock();
    try {
      await archiveCachedFirstPages();
      await collector.runSingleRound();
    } finally {
      await foregroundService.releaseWakeLock();
      await refreshServerDiagnostics();
    }
  }

  /// Clears a tripped circuit breaker and restarts collection if in server mode.
  Future<void> resetCircuitBreaker() async {
    final collector = _collector;
    if (collector != null) {
      collector.resetCircuitBreaker();
      if (!collector.isRunning && state.serverRunning) {
        unawaited(archiveCachedFirstPages());
      unawaited(collector.start());
      }
      _onCollectorStatus(collector.status);
    } else if (state.role == SyncRole.server) {
      await startServer();
    }
  }

  Future<void> refreshServerDiagnostics() async {
    if (_destroyed) return;
    final ips = await discoverLocalIpv4Addresses();
    if (_destroyed) return;
    final stats = await archive.stats();
    if (_destroyed) return;
    final ignoring = await foregroundService.isIgnoringBatteryOptimizations();
    if (_destroyed) return;
    final activeTunnel = _tunnel;
    update(
      state.copyWith(
        lanAddresses: ips,
        totalRows: stats.totalRows,
        collectedToday: stats.collectedToday,
        chunkCount: stats.chunkCount,
        gapCount: stats.gapCount,
        ignoringBatteryOptimizations: ignoring,
        tunnelState: activeTunnel?.state,
        tunnelError: activeTunnel?.lastError,
        clearTunnelError: activeTunnel != null && activeTunnel.lastError == null,
        tunnelAttempt: activeTunnel?.reconnectAttempt,
        tunnelLastConnectedAt: activeTunnel?.lastConnectedAt,
        tunnelLastReceivedAt: activeTunnel?.lastReceivedAt,
      ),
    );
  }

  Future<void> requestIgnoreBatteryOptimizations() async {
    await foregroundService.requestIgnoreBatteryOptimizations();
    final ignoring = await foregroundService.isIgnoringBatteryOptimizations();
    if (!_destroyed) {
      update(state.copyWith(ignoringBatteryOptimizations: ignoring));
    }
  }

  /// Tests client connectivity, forcing a fresh LAN probe first so returning home restores LAN routing.
  Future<SyncClientStatus> testConnection() async {
    final client = _requireClient();
    final status = await client.getStatus(forceReprobeLan: true);
    update(
      state.copyWith(
        lastServerStatus: status,
        lastSyncRoute: status.route,
        clearLastSyncError: true,
        serverAlertCode: status.alertCode,
        serverAlertMessage: status.alertMessage,
        clearServerAlert: status.alertCode == null,
      ),
    );
    return status;
  }

  /// Runs an incremental pull from the collector server and persists `lastSyncedSeq` after all pages commit.
  Future<SyncRunResult?> syncNow({bool respectThrottle = false}) {
    final existing = _activeSync;
    if (existing != null) return existing;
    if (state.role != SyncRole.client) return Future.value(null);
    final client = _client;
    if (client == null || !client.isConfigured) return Future.value(null);
    if (respectThrottle && state.lastSyncAt != null) {
      if (_now().difference(state.lastSyncAt!) < autoSyncThrottle) {
        return Future.value(null);
      }
    }

    final future = _executeSync(client, forceReprobeLan: !respectThrottle);
    _activeSync = future;
    future.whenComplete(() {
      if (identical(_activeSync, future)) _activeSync = null;
    });
    return future;
  }

  Future<SyncRunResult?> _executeSync(SyncClient client, {bool forceReprobeLan = false}) async {
    update(state.copyWith(syncing: true, clearLastSyncError: true));
    try {
      final sinceSeq = prefs.get<int>(optionSyncClientLastSeq) ?? 0;
      final result = await client.syncAll(
        feedCache: feedCache,
        sinceSeq: sinceSeq,
        forceReprobeLan: forceReprobeLan,
        persistLastSeq: (nextSeq) async {
          await prefs.set<int>(optionSyncClientLastSeq, nextSeq);
        },
      );
      final updatedSettings = SyncSettingsData.fromPrefs(prefs);
      update(
        state.copyWith(
          syncing: false,
          settings: updatedSettings,
          lastSyncAt: _now(),
          lastSyncAdded: result.addedPosts,
          lastSyncRoute: result.route,
          lastSyncTruncated: result.truncated,
          lastSyncGaps: result.gaps.length,
          lastSyncUnmatchedChunks: result.unmatchedChunkHashes.length,
          clearLastSyncError: true,
        ),
      );
      _syncCompleted.add(result);
      unawaited(_refreshServerAlertQuietly(client));
      return result;
    } catch (error) {
      if (!_destroyed) {
        update(state.copyWith(syncing: false, lastSyncError: error.toString()));
      }
      return null;
    }
  }

  Future<void> _refreshServerAlertQuietly(SyncClient client) async {
    try {
      final status = await client.getStatus();
      if (_destroyed) return;
      update(
        state.copyWith(
          lastServerStatus: status,
          serverAlertCode: status.alertCode,
          serverAlertMessage: status.alertMessage,
          clearServerAlert: status.alertCode == null,
        ),
      );
    } catch (_) {
      // Non-fatal: sync data already succeeded.
    }
  }

  /// Pulls non-sensitive subscriptions/groups/muted-repost config from the collector server.
  /// Resets `lastSyncedSeq` to `0` when chunk hashes change or are added so previously skipped posts catch up.
  Future<void> pullConfig() async {
    final client = _requireClient();
    update(state.copyWith(configBusy: true, clearLastSyncError: true));
    try {
      final beforeHashes = await _resolveLiveChunkHashes();
      final payload = await client.getConfig();
      await configBackend.writeConfig(payload);
      await onConfigPulled?.call();
      await feedCache.purgeOrphans();
      final afterHashes = await _resolveLiveChunkHashes();
      if (afterHashes.isNotEmpty && afterHashes.difference(beforeHashes).isNotEmpty) {
        await prefs.set<int>(optionSyncClientLastSeq, 0);
        if (!_destroyed) {
          update(
            state.copyWith(
              settings: SyncSettingsData.fromPrefs(prefs),
              lastSyncUnmatchedChunks: 0,
            ),
          );
        }
      }
    } catch (error) {
      if (!_destroyed) update(state.copyWith(lastSyncError: error.toString()));
      rethrow;
    } finally {
      if (!_destroyed) update(state.copyWith(configBusy: false));
    }
  }

  Future<Set<String>> _resolveLiveChunkHashes() async {
    final loader = loadLiveChunkHashes;
    if (loader != null) return loader();
    return feedCache.liveHashes ?? const <String>{};
  }

  /// Pushes non-sensitive subscriptions/groups/muted-repost config to the collector server.
  Future<void> pushConfig() async {
    final client = _requireClient();
    update(state.copyWith(configBusy: true, clearLastSyncError: true));
    try {
      final payload = await configBackend.readConfig();
      validateSyncConfigPayload(payload);
      final route = await client.putConfig(payload);
      if (!_destroyed) update(state.copyWith(lastSyncRoute: route));
    } catch (error) {
      if (!_destroyed) update(state.copyWith(lastSyncError: error.toString()));
      rethrow;
    } finally {
      if (!_destroyed) update(state.copyWith(configBusy: false));
    }
  }

  Future<TweetStatus> proxyGetTweet(String id, {String? cursor}) =>
      _requireClient().getTweet(id, cursor: cursor);

  Future<Profile> proxyGetProfileByScreenName(String screenName) =>
      _requireClient().getProfileByScreenName(screenName);

  Future<TweetStatus> proxyGetProfileTweets(
    String userId, {
    required bool includeReplies,
    String? cursor,
  }) => _requireClient().getProfileTweets(userId, includeReplies: includeReplies, cursor: cursor);

  Future<TweetStatus> proxySearchTweets(String query, {String? cursor, int limit = 20}) =>
      _requireClient().searchTweets(query, cursor: cursor, limit: limit);

  /// Lists backfill tasks from local SQLite (collector server) or via `/v1/backfill/tasks` (client).
  Future<List<SyncBackfillTask>> listBackfillTasks() async {
    if (isServerMode) {
      return _requireBackfillStore().listTasks();
    }
    if (isClientMode) {
      return _requireClient().listBackfillTasks();
    }
    return const [];
  }

  /// Creates a backfill task on the collector server (either locally in server mode or via API in client mode).
  Future<SyncBackfillTask> createBackfillTask(SyncBackfillCreateRequest request) async {
    if (isServerMode) {
      final store = _requireBackfillStore();
      final estimated = await _backfillService?.estimateTotalUnits(request);
      final task = await store.createTask(request, initialTotalUnits: estimated);
      _collector?.wakeNow();
      return task;
    }
    if (isClientMode) {
      return _requireClient().createBackfillTask(request);
    }
    throw const SyncException('Backfill tasks require collector server or sync client mode', errorCode: 'unsupported_role');
  }

  Future<SyncBackfillTask> pauseBackfillTask(String id) async {
    if (isServerMode) {
      final task = await _requireBackfillStore().pauseTask(id);
      if (task == null) throw const SyncException('Backfill task not found', statusCode: 404, errorCode: 'not_found');
      _collector?.wakeNow();
      return task;
    }
    return _requireClient().pauseBackfillTask(id);
  }

  Future<SyncBackfillTask> resumeBackfillTask(String id) async {
    if (isServerMode) {
      final task = await _requireBackfillStore().resumeTask(id);
      if (task == null) throw const SyncException('Backfill task not found', statusCode: 404, errorCode: 'not_found');
      _collector?.wakeNow();
      return task;
    }
    return _requireClient().resumeBackfillTask(id);
  }

  Future<SyncBackfillTask> cancelBackfillTask(String id) async {
    if (isServerMode) {
      final task = await _requireBackfillStore().cancelTask(id);
      if (task == null) throw const SyncException('Backfill task not found', statusCode: 404, errorCode: 'not_found');
      _collector?.wakeNow();
      return task;
    }
    return _requireClient().cancelBackfillTask(id);
  }

  Future<void> deleteBackfillTask(String id) async {
    if (isServerMode) {
      await _requireBackfillStore().deleteTask(id);
      return;
    }
    await _requireClient().deleteBackfillTask(id);
  }

  Future<SyncBackfillResultsPage> loadBackfillResults(
    String id, {
    int limit = 200,
    int offset = 0,
  }) async {
    if (isServerMode) {
      final page = await archive.queryChunkResults(backfillTaskChunkHash(id), limit: limit, offset: offset);
      return SyncBackfillResultsPage(
        taskId: id,
        total: page.total,
        limit: limit,
        offset: offset,
        items: page.items,
      );
    }
    return _requireClient().fetchBackfillResults(id, limit: limit, offset: offset);
  }

  SyncBackfillStore _requireBackfillStore() {
    final store = backfillStore;
    if (store == null) {
      throw const SyncException('Backfill task store is not configured', errorCode: 'backfill_unavailable');
    }
    return store;
  }

  SyncClient _requireClient() {
    final client = _client;
    if (client == null || !client.isConfigured) {
      throw const SyncException('Sync server URL or token is not configured', errorCode: 'missing_config');
    }
    return client;
  }

  void _rebuildClient(SyncSettingsData settings) {
    _client = settings.hasClientConfig ? _clientFactory(settings) : null;
  }

  void _onCollectorStatus(SyncCollectorStatus status) {
    if (_destroyed) return;
    update(
      state.copyWith(
        collectorStatus: status,
        collectedToday: status.collectedToday,
        gapCount: status.gapCount,
      ),
    );
    unawaited(
      foregroundService.updateNotification(
        title: status.alertCode != null ? 'QuaX Mod Sync Alert' : 'QuaX Mod Sync Collector',
        text: _formatNotificationText(status, state.tunnelState, tunnelAttempt: state.tunnelAttempt),
      ),
    );
  }

  void _onTunnelState(SyncTunnelState next, String? error) {
    if (_destroyed) return;
    final activeTunnel = _tunnel;
    final attempt = activeTunnel?.reconnectAttempt ?? (next == SyncTunnelState.reconnecting ? state.tunnelAttempt : 0);
    update(
      state.copyWith(
        tunnelState: next,
        tunnelError: error,
        clearTunnelError: error == null,
        tunnelAttempt: attempt,
        tunnelLastConnectedAt: activeTunnel?.lastConnectedAt,
        tunnelLastReceivedAt: activeTunnel?.lastReceivedAt,
      ),
    );
    unawaited(
      foregroundService.updateNotification(
        title: state.collectorStatus.alertCode != null ? 'QuaX Mod Sync Alert' : 'QuaX Mod Sync Collector',
        text: _formatNotificationText(state.collectorStatus, next, tunnelAttempt: attempt),
      ),
    );
  }

  String _formatNotificationText(
    SyncCollectorStatus status,
    SyncTunnelState tunnelState, {
    int tunnelAttempt = 0,
  }) {
    if (status.alertCode != null) {
      return 'Alert: ${status.alertCode} • Today: ${status.collectedToday}';
    }
    final phase = switch (status.phase) {
      SyncCollectorPhase.running => 'Collecting',
      SyncCollectorPhase.sleeping => 'Idle',
      SyncCollectorPhase.rateLimited => 'Rate limited',
      SyncCollectorPhase.pausedQuietHours => 'Quiet hours',
      SyncCollectorPhase.circuitBroken => 'Circuit broken',
      SyncCollectorPhase.stopped => 'Stopped',
      SyncCollectorPhase.idle => 'Ready',
    };
    final lastPoll = status.lastPollAt;
    final pollLabel = lastPoll == null
        ? 'never'
        : '${lastPoll.hour.toString().padLeft(2, '0')}:${lastPoll.minute.toString().padLeft(2, '0')}';
    final tunnelLabel = switch (tunnelState) {
      SyncTunnelState.connected => 'Tunnel ON',
      SyncTunnelState.connecting => 'Tunnel connecting',
      SyncTunnelState.reconnecting => tunnelAttempt > 0 ? 'Tunnel retrying #$tunnelAttempt' : 'Tunnel retrying',
      SyncTunnelState.disconnected || SyncTunnelState.stopped => 'LAN only',
    };
    return '$phase • Today: ${status.collectedToday} • Last: $pollLabel • $tunnelLabel';
  }

  @override
  Future<void> destroy() async {
    _destroyed = true;
    await stopServer();
    await _syncCompleted.close();
    await super.destroy();
  }
}
