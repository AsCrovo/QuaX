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

import '../ui/pump_app.dart';

/// In-memory [SyncController] stub so widget tests never block on real `sqflite_common_ffi` isolate I/O
/// inside Flutter's fake-async test zone.
class _FakeBackfillSyncController extends SyncController {
  final List<SyncBackfillTask> _tasks;
  int _seq = 1;

  _FakeBackfillSyncController({
    required PrefServiceCache prefs,
    List<SyncBackfillTask> initialTasks = const [],
  }) : _tasks = List.of(initialTasks),
       super(
         prefs: prefs,
         feedCache: FeedCache(Repository.writable),
         archive: SyncArchiveStore(Repository.writable),
         configBackend: SqliteSyncConfigBackend(Repository.writable, prefs: prefs),
         hasLocalAccount: () => false,
       );

  @override
  Future<List<SyncBackfillTask>> listBackfillTasks() async => List.unmodifiable(_tasks);

  @override
  Future<SyncBackfillTask> createBackfillTask(SyncBackfillCreateRequest request) async {
    final now = DateTime(2027, 1, 2, 12, 0);
    final task = SyncBackfillTask(
      id: 'fake-${_seq++}',
      targetKind: request.targetKind,
      targetId: request.targetId,
      targetLabel: request.targetLabel.isEmpty ? request.targetKind.wireName : request.targetLabel,
      startDay: request.startDay,
      endDay: request.endDay,
      scheduleMode: request.scheduleMode,
      idleStartHour: request.idleStartHour,
      idleEndHour: request.idleEndHour,
      maxPagesPerDay: request.maxPagesPerDay,
      status: BackfillTaskStatus.queued,
      totalUnits: 1,
      currentDay: request.startDay,
      createdAt: now,
      updatedAt: now,
    );
    _tasks.insert(0, task);
    return task;
  }

  @override
  Future<SyncBackfillTask> pauseBackfillTask(String id) async {
    final idx = _tasks.indexWhere((t) => t.id == id);
    return _tasks[idx] = _tasks[idx].copyWith(status: BackfillTaskStatus.paused);
  }

  @override
  Future<SyncBackfillTask> resumeBackfillTask(String id) async {
    final idx = _tasks.indexWhere((t) => t.id == id);
    return _tasks[idx] = _tasks[idx].copyWith(status: BackfillTaskStatus.queued);
  }

  @override
  Future<SyncBackfillTask> cancelBackfillTask(String id) async {
    final idx = _tasks.indexWhere((t) => t.id == id);
    return _tasks[idx] = _tasks[idx].copyWith(status: BackfillTaskStatus.cancelled);
  }

  @override
  Future<void> deleteBackfillTask(String id) async {
    _tasks.removeWhere((t) => t.id == id);
  }

  @override
  Future<SyncBackfillResultsPage> loadBackfillResults(
    String id, {
    int limit = 200,
    int offset = 0,
  }) async => SyncBackfillResultsPage(
    taskId: id,
    total: 0,
    limit: limit,
    offset: offset,
    items: const [],
  );
}

_FakeBackfillSyncController _makeServerController({List<SyncBackfillTask> initialTasks = const []}) {
  final prefs = PrefServiceCache(
    defaults: {
      ...syncPrefDefaults,
      optionSyncRole: 'server',
      optionSyncServerPort: 8765,
    },
  );
  return _FakeBackfillSyncController(prefs: prefs, initialTasks: initialTasks);
}

void main() {
  testWidgets('Should render empty state, task cards, actions, and create dialog on SyncBackfillScreen',
      (tester) async {
    tester.view
      ..physicalSize = const Size(1080, 2400)
      ..devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);

    final controller = _makeServerController();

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

    await tester.tap(find.text('Pause'));
    await tester.pumpAndSettle();
    expect(find.text('Paused'), findsOneWidget);
    expect(find.text('Resume'), findsOneWidget);
  });

  testWidgets('Should show View results button for user task and localized Chinese UI', (tester) async {
    tester.view
      ..physicalSize = const Size(1080, 2400)
      ..devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);

    final now = DateTime(2027, 1, 2, 12, 0);
    final controller = _makeServerController(
      initialTasks: [
        SyncBackfillTask(
          id: 'u-task-1',
          targetKind: BackfillTargetKind.user,
          targetId: 'alice',
          targetLabel: '@alice',
          startDay: '2027-01-01',
          endDay: '2027-01-03',
          scheduleMode: BackfillScheduleMode.idleWindow,
          idleStartHour: 23,
          idleEndHour: 7,
          status: BackfillTaskStatus.queued,
          totalUnits: 3,
          completedUnits: 1,
          currentDay: '2027-01-02',
          collectedCount: 12,
          createdAt: now,
          updatedAt: now,
        ),
      ],
    );

    await pumpInApp(
      tester,
      Provider<SyncController>.value(
        value: controller,
        child: SyncBackfillScreen(
          loadGroups: () async => const [],
          loadLists: () async => const [],
        ),
      ),
      prefs: syncPrefDefaults,
      locale: const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    );

    expect(find.text('按日期补抓任务'), findsOneWidget);
    expect(find.text('@alice'), findsOneWidget);
    expect(find.text('2027-01-01 → 2027-01-03'), findsOneWidget);
    expect(find.text('时段 23:00–07:00'), findsOneWidget);
    expect(find.text('查看结果'), findsOneWidget);
    expect(find.text('排队中'), findsOneWidget);
    expect(find.text('1/3 单元'), findsOneWidget);
    expect(find.text('已抓 12 条'), findsOneWidget);
    expect(find.text('5 页/天'), findsOneWidget);
  });

  testWidgets('Should support unlimited pages toggle in dialog and render Unlimited pages badge', (tester) async {
    tester.view
      ..physicalSize = const Size(1080, 2400)
      ..devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);

    final controller = _makeServerController();

    await pumpInApp(
      tester,
      Provider<SyncController>.value(
        value: controller,
        child: SyncBackfillScreen(
          loadGroups: () async => const [],
          loadLists: () async => const [],
        ),
      ),
      prefs: syncPrefDefaults,
    );

    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();

    expect(find.text('Unlimited pages per day'), findsOneWidget);
    expect(find.text('Max pages per day'), findsOneWidget);

    final switchTile = find.widgetWithText(SwitchListTile, 'Unlimited pages per day');
    await tester.ensureVisible(switchTile);
    await tester.tap(switchTile);
    await tester.pumpAndSettle();

    final pagesDropdown = tester.widget<DropdownButtonFormField<int>>(
      find.byType(DropdownButtonFormField<int>).last,
    );
    expect(pagesDropdown.decoration.labelText, 'Max pages per day');
    expect(pagesDropdown.decoration.suffixText, 'pages');
    expect(pagesDropdown.onChanged, isNull, reason: 'Numeric dropdown must be disabled when unlimited is on');

    await tester.tap(find.text('Create task'));
    await tester.pumpAndSettle();

    expect((await controller.listBackfillTasks()).single.maxPagesPerDay, 0);
    expect(find.text('Unlimited pages'), findsOneWidget);
    expect(find.text('0p/day'), findsNothing);
  });

  testWidgets('Should render Chinese unlimited pages label when maxPagesPerDay is 0', (tester) async {
    tester.view
      ..physicalSize = const Size(1080, 2400)
      ..devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);

    final now = DateTime(2027, 1, 2, 12, 0);
    final controller = _makeServerController(
      initialTasks: [
        SyncBackfillTask(
          id: 'u-task-unlimited',
          targetKind: BackfillTargetKind.allGroups,
          targetId: '',
          targetLabel: '全部分组',
          startDay: '2027-01-01',
          endDay: '2027-01-01',
          maxPagesPerDay: 0,
          status: BackfillTaskStatus.queued,
          totalUnits: 1,
          createdAt: now,
          updatedAt: now,
        ),
      ],
    );

    await pumpInApp(
      tester,
      Provider<SyncController>.value(
        value: controller,
        child: SyncBackfillScreen(
          loadGroups: () async => const [],
          loadLists: () async => const [],
        ),
      ),
      prefs: syncPrefDefaults,
      locale: const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
    );

    expect(find.text('不限页数'), findsOneWidget);
    expect(find.text('0 页/天'), findsNothing);
  });
}
