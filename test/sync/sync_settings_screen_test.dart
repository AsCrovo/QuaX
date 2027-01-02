import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pref/pref.dart';
import 'package:provider/provider.dart';
import 'package:quax/constants.dart';
import 'package:quax/database/repository.dart';
import 'package:quax/group/_feed.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/settings/sync_settings_screen.dart';
import 'package:quax/sync/sync_archive_store.dart';
import 'package:quax/sync/sync_config.dart';
import 'package:quax/sync/sync_config_service.dart';
import 'package:quax/sync/sync_controller.dart';
import 'package:quax/sync/sync_relay_tunnel.dart';

import '../group/open_feed.dart';
import '../ui/pump_app.dart';

SyncController _makeController(Map<String, Object> overrides) {
  final prefs = PrefServiceCache(defaults: {...syncPrefDefaults, ...overrides});
  return SyncController(
    prefs: prefs,
    feedCache: FeedCache(Repository.writable),
    archive: SyncArchiveStore(Repository.writable),
    configBackend: SqliteSyncConfigBackend(Repository.writable, prefs: prefs),
    hasLocalAccount: () => false,
  );
}

void main() {
  useFreshDatabase();

  testWidgets('Should render SyncSettingsScreen and switch between standalone, collector, and client modes',
      (tester) async {
    tester.view
      ..physicalSize = const Size(1080, 2400)
      ..devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);

    final controller = _makeController({
      optionSyncRole: 'standalone',
      optionSyncServerPort: 8765,
      optionSyncClientLanUrl: 'http://192.168.1.100:8765',
      optionSyncClientRemoteUrl: 'https://relay.example.com/quax-sync',
    });

    await pumpInApp(
      tester,
      Provider<SyncController>.value(
        value: controller,
        child: const SyncSettingsScreen(),
      ),
      prefs: syncPrefDefaults,
    );

    expect(find.text('Collector & Sync'), findsOneWidget);
    expect(find.text('Standalone'), findsOneWidget);

    // Switch to Collector mode.
    await tester.tap(find.text('Collector'));
    await tester.pumpAndSettle();
    expect(find.text('Collector status'), findsOneWidget,
        reason: 'Collector role should display the collector dashboard');
    expect(find.text('Copy pairing'), findsOneWidget,
        reason: 'Collector role should expose one-tap pairing export');

    // Switch to Client mode.
    await tester.tap(find.text('Client'));
    await tester.pumpAndSettle();
    expect(find.text('Sync status'), findsOneWidget,
        reason: 'Client role should display the sync status dashboard');
    expect(find.text('Paste pairing'), findsOneWidget,
        reason: 'Client role should expose one-tap pairing import');
    expect(find.text('Prefer collector proxy for details & search'), findsOneWidget,
        reason: 'Client role should expose the read-only proxy preference switch');
  });

  testWidgets('Should show friendly sync empty state instead of NoAccountAvailableException in client mode',
      (tester) async {
    final controller = _makeController({
      optionSyncRole: 'client',
      optionSyncClientLanUrl: 'http://192.168.1.100:8765',
      optionSyncClientToken: 'token-123',
    });

    await pumpInApp(
      tester,
      Provider<SyncController>.value(
        value: controller,
        child: EmptyGroupFeed(groupId: 'g1', accounts: () async => []),
      ),
      prefs: syncPrefDefaults,
    );

    expect(find.text('No account available right now'), findsNothing,
        reason: 'Sync-client mode must not treat missing local X accounts as an error on group feeds');
    expect(find.text('Sync now'), findsOneWidget,
        reason: 'Empty group feed in client mode should invite syncing from the collector');
  });

  testWidgets('Should render concise interval labels with suffixText units and detailed tunnel status',
      (tester) async {
    tester.view
      ..physicalSize = const Size(1080, 2400)
      ..devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);

    final controller = _makeController({
      optionSyncRole: 'server',
      optionSyncServerPort: 8765,
      optionSyncServerRelayEnabled: true,
      optionSyncServerRelayUrl: 'wss://relay.example.com/quax-sync/tunnel',
    });
    controller.update(
      controller.state.copyWith(
        serverRunning: true,
        tunnelState: SyncTunnelState.reconnecting,
        tunnelAttempt: 3,
        tunnelError: 'heartbeat_timeout',
      ),
    );

    await pumpInApp(
      tester,
      Provider<SyncController>.value(
        value: controller,
        child: const SyncSettingsScreen(),
      ),
      prefs: syncPrefDefaults,
    );

    expect(find.text('Reconnecting (#3)'), findsOneWidget,
        reason: 'Server dashboard must show reconnecting state and retry attempt count');
    expect(find.text('Last disconnect: heartbeat_timeout'), findsOneWidget,
        reason: 'Server dashboard must surface the last disconnect reason');
    expect(find.text('Reconnect tunnel'), findsOneWidget,
        reason: 'Server dashboard must offer manual tunnel reconnect when disconnected');

    expect(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.labelText == 'Retention' && w.decoration?.suffixText == 'days',
      ),
      findsOneWidget,
      reason: 'Retention field should use concise label with days unit in suffixText',
    );
    expect(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.labelText == 'Request interval' && w.decoration?.suffixText == 's',
      ),
      findsOneWidget,
      reason: 'Request interval field should use concise label with unit in suffixText',
    );
    expect(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.labelText == 'Round interval' && w.decoration?.suffixText == 'min',
      ),
      findsOneWidget,
      reason: 'Round interval field should use concise label with unit in suffixText',
    );
  });

  testWidgets('Should render Chinese concise interval labels with suffixText units', (tester) async {
    tester.view
      ..physicalSize = const Size(1080, 2400)
      ..devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);

    final controller = _makeController({
      optionSyncRole: 'server',
      optionSyncServerPort: 8765,
    });

    await pumpInApp(
      tester,
      Provider<SyncController>.value(
        value: controller,
        child: const SyncSettingsScreen(),
      ),
      prefs: syncPrefDefaults,
      locale: const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    );

    expect(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.labelText == '归档保留' && w.decoration?.suffixText == '天',
      ),
      findsOneWidget,
      reason: 'Chinese retention field should use concise label with unit in suffixText',
    );
    expect(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.labelText == '单次请求间隔' && w.decoration?.suffixText == '秒',
      ),
      findsOneWidget,
      reason: 'Chinese request interval field should avoid parenthesized unit in label',
    );
    expect(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.labelText == '轮间休眠' && w.decoration?.suffixText == '分钟',
      ),
      findsOneWidget,
      reason: 'Chinese round interval field should avoid parenthesized unit in label',
    );
  });
}
