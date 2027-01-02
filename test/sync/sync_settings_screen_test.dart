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
}
