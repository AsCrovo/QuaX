import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pref/pref.dart';
import 'package:provider/provider.dart';
import 'package:quax/constants.dart';
import 'package:quax/database/entities.dart';
import 'package:quax/database/repository.dart';
import 'package:quax/group/feed_cache.dart';
import 'package:quax/settings/sync_backfill_screen.dart';
import 'package:quax/sync/sync_archive_store.dart';
import 'package:quax/sync/sync_backfill_store.dart';
import 'package:quax/sync/sync_config.dart';
import 'package:quax/sync/sync_config_service.dart';
import 'package:quax/sync/sync_controller.dart';

import '../group/open_feed.dart';
import '../ui/pump_app.dart';

SyncController _makeServerController(SyncBackfillStore backfillStore) {
  final prefs = PrefServiceCache(
    defaults: {
      ...syncPrefDefaults,
      optionSyncRole: 'server',
      optionSyncServerPort: 8765,
    },
  );
  return SyncController(
    prefs: prefs,
    feedCache: FeedCache(Repository.writable),
    archive: SyncArchiveStore(Repository.writable),
    backfillStore: backfillStore,
    configBackend: SqliteSyncConfigBackend(Repository.writable, prefs: prefs),
    hasLocalAccount: () => false,
  );
}

void main() {
  useFreshDatabase();

  testWidgets('Should render empty state, task cards, actions, and create dialog on SyncBackfillScreen',
      (tester) async {
    tester.view
      ..physicalSize = const Size(1080, 2400)
      ..devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);

    final store = SyncBackfillStore(Repository.writable);
    final controller = _makeServerController(store);

    await pumpInApp(
      tester,
      Provider<SyncController>.value(
        value: controller,
        child: SyncBackfillScreen(
          loadGroups: () async => [
            SubscriptionGroupGet(
              id: 'g1',
              name: 'Design',
              icon: '',
              subscriptions: const [],
              includeReplies: true,
              includeRetweets: true,
            ),
          ],
          loadLists: () async => [
            ListSubscription(id: '12345', name: 'Flutter Devs', bannerUrl: null, createdAt: DateTime(2026)),
          ],
        ),
      ),
      prefs: syncPrefDefaults,
    );
    await tester.pumpAndSettle();

    expect(find.text('No backfill tasks yet'), findsOneWidget);

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    expect(find.text('Create task'), findsOneWidget);
    await tester.tap(find.text('Create task'));
    await tester.pumpAndSettle();

    expect(find.text('All groups'), findsWidgets);
    expect(find.text('Queued'), findsOneWidget);
    expect(find.text('Pause'), findsOneWidget);
    expect(find.text('Cancel'), findsOneWidget);
  });

  testWidgets('Should show View results button for user task and localized Chinese UI', (tester) async {
    tester.view
      ..physicalSize = const Size(1080, 2400)
      ..devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);

    final store = SyncBackfillStore(Repository.writable);
    await store.createTask(
      const SyncBackfillCreateRequest(
        targetKind: BackfillTargetKind.user,
        targetId: 'alice',
        targetLabel: '@alice',
        startDay: '2027-01-01',
        endDay: '2027-01-03',
        scheduleMode: BackfillScheduleMode.idleWindow,
        idleStartHour: 23,
        idleEndHour: 7,
      ),
    );
    final controller = _makeServerController(store);

    await pumpInApp(
      tester,
      Provider<SyncController>.value(
        value: controller,
        child: const SyncBackfillScreen(),
      ),
      prefs: syncPrefDefaults,
      locale: const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    );
    await tester.pumpAndSettle();

    expect(find.text('按日期补抓任务'), findsOneWidget);
    expect(find.text('@alice'), findsOneWidget);
    expect(find.text('2027-01-01 → 2027-01-03'), findsOneWidget);
    expect(find.text('时段 23:00–07:00'), findsOneWidget);
    expect(find.text('查看结果'), findsOneWidget);
    expect(find.text('排队中'), findsOneWidget);
  });
}
