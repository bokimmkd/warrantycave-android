import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:warranty_cave/data/firebase_services.dart';
import 'package:warranty_cave/data/services.dart';
import 'package:warranty_cave/domain/models.dart';
import 'package:warranty_cave/presentation/app_controller.dart';

import 'guest_accounts_test.dart' show Accounts, Cloud, Notifications, Photos;

WarrantyItem _item(String id, {String? name, DateTime? expiry}) => WarrantyItem(
  id: id,
  productType: 'Phone',
  productName: name ?? id,
  createdAt: DateTime(2026),
  purchaseDate: DateTime(2026),
  expiryDate: expiry ?? DateTime(2099),
  durationLabel: 'Custom',
  createdOnPlan: PlanTier.basic,
);

class _Cloud extends Cloud {
  final remote = <String, WarrantyItem>{};
  bool failUpload = false;
  Completer<void>? reading;
  Completer<void>? release;

  @override
  Future<CloudBootstrapResult> bootstrap(
    String uid,
    List<WarrantyItem> local,
    AppSettings settings,
  ) async {
    final merged = mergeAccountWarranties(
      local,
      remote.values.toList(),
      settings.pendingCloudDeletionIds,
    );
    for (final item in merged) {
      if (warrantyNeedsUpload(item, remote[item.id])) {
        await saveItem(uid, item);
      }
    }
    return CloudBootstrapResult(merged, settings);
  }

  @override
  Future<void> saveItem(String uid, WarrantyItem item) async {
    if (failUpload) throw StateError('simulated upload failure');
    remote[item.id] = item;
  }

  @override
  Future<CloudBootstrapResult> refresh(String uid, AppSettings settings) async {
    final snapshot = remote.values.toList();
    reading?.complete();
    await release?.future;
    return CloudBootstrapResult(snapshot, settings);
  }
}

class _Storage extends JsonLocalStorageService {
  _Storage(Directory dir) : super(directory: dir);
  bool fail = false;
  @override
  Future<void> save(List<WarrantyItem> items, AppSettings settings) async {
    if (fail) throw StateError('simulated disk full');
    return super.save(items, settings);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late AppController app;
  late _Cloud cloud;
  late Directory dir;
  late _Storage store;
  late Notifications notices;
  Future<List<String>> savedIds() async {
    final disk = await JsonLocalStorageService(
      directory: dir,
    ).activate('A', email: 'A@test.com');
    return disk.$1.map((e) => e.id).toList();
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('wc-audit-');
    store = _Storage(dir);
    cloud = _Cloud();
    notices = Notifications();
    app = AppController(
      storage: store,
      accounts: Accounts(),
      cloud: cloud,
      photos: Photos(),
      notifications: notices,
      subscriptions: LocalSubscriptionService(),
    );
    await app.initialize();
    while (!app.deferredServicesReady) {
      await Future<void>.delayed(Duration.zero);
    }
    await app.signIn('A@test.com', 'password');
    expect(app.effectivePlan, PlanTier.basic);
    expect(app.lastCloudSync, isNotNull);
  });
  tearDown(() async {
    app.dispose();
    await dir.delete(recursive: true);
  });

  test('uploaded item survives an ordinary refresh', () async {
    await app.upsert(_item('uploaded'));
    expect(cloud.remote.keys, contains('uploaded'));
    await app.refreshCloud();
    expect(await savedIds(), contains('uploaded'));
  });

  test('ordinary plan expiry keeps the downloaded warranty', () async {
    await app.upsert(_item('uploaded'));
    cloud.plan = PlanTier.free;
    await app.refreshCloud();
    expect(app.effectivePlan, PlanTier.free);
    expect(await savedIds(), contains('uploaded'));
  });

  test('a pending edit survives refresh when upload failed', () async {
    await app.upsert(_item('phone', name: 'original'));
    cloud.failUpload = true;
    await app.upsert(_item('phone', name: 'revised'));
    expect(app.cloudError, isNotNull);
    expect(app.items.single.productName, 'revised');
    cloud.failUpload = false;
    await app.refreshCloud();
    final disk = await JsonLocalStorageService(
      directory: dir,
    ).activate('A', email: 'A@test.com');
    expect(disk.$1.single.productName, 'revised');
  });

  test(
    'pending upload survives restart and retry without a second copy',
    () async {
      cloud.failUpload = true;
      await app.upsert(_item('offline'));
      expect(app.settings.syncedWarrantyIds, isNot(contains('offline')));
      app.dispose();
      app = AppController(
        storage: JsonLocalStorageService(directory: dir),
        accounts: Accounts(),
        cloud: cloud,
        notifications: notices,
        photos: Photos(),
        subscriptions: LocalSubscriptionService(),
      );
      await app.initialize();
      while (!app.deferredServicesReady) {
        await Future<void>.delayed(Duration.zero);
      }
      await app.signIn('A@test.com', 'password');
      expect(app.items.single.id, 'offline');
      expect(cloud.remote, isEmpty);
      cloud.failUpload = false;
      await app.refreshCloud();
      expect(cloud.remote.keys, ['offline']);
      expect(app.settings.syncedWarrantyIds, ['offline']);
      await app.refreshCloud();
      expect(await savedIds(), ['offline']);
    },
  );

  test('pull-to-refresh retains a locally committed, failed upload', () async {
    cloud.failUpload = true;
    await app.upsert(_item('new'));
    expect(app.cloudError, isNotNull);
    expect(await savedIds(), contains('new'));
    cloud.failUpload = false;
    await app.refreshCloud();
    expect(await savedIds(), contains('new'));
  });

  test('refresh noticing plan expiry preserves local-only records', () async {
    cloud.failUpload = true;
    await app.upsert(_item('pending'));
    cloud.failUpload = false;
    cloud.plan = PlanTier.free;
    await app.refreshCloud();
    expect(app.effectivePlan, PlanTier.free);
    expect(await savedIds(), contains('pending'));
  });

  test('a stale refresh response cannot overwrite a concurrent save', () async {
    cloud.reading = Completer<void>();
    cloud.release = Completer<void>();
    final refresh = app.refreshCloud();
    await cloud.reading!.future;
    try {
      await app.upsert(_item('saved-during-refresh'));
      expect(cloud.remote.keys, contains('saved-during-refresh'));
    } finally {
      cloud.release!.complete();
      await refresh;
    }
    expect(await savedIds(), contains('saved-during-refresh'));
  });

  test('re-login does not undo a remote edit to a clean record', () async {
    await app.upsert(_item('phone', name: 'First'));
    await app.signOut();
    cloud.remote['phone'] = _item('phone', name: 'Revised on device B');
    await app.signIn('A@test.com', 'password');
    expect(cloud.remote['phone']!.productName, 'Revised on device B');
  });

  test('re-login does not resurrect a remote deletion', () async {
    await app.upsert(_item('phone'));
    await app.signOut();
    cloud.remote.remove('phone');
    await app.signIn('A@test.com', 'password');
    expect(cloud.remote, isEmpty);
  });

  test('remote deletion cancels the local reminder on refresh', () async {
    await app.upsert(_item('phone'));
    expect(notices.scheduled, contains('phone'));
    cloud.remote.remove('phone');
    await app.refreshCloud();
    expect(app.items, isEmpty);
    expect(notices.scheduled, isNot(contains('phone')));
  });

  test('a failed local insert is not committed by an unrelated save', () async {
    store.fail = true;
    await expectLater(app.upsert(_item('discarded')), throwsStateError);
    store.fail = false;
    await app.upsert(_item('wanted'));
    expect(await savedIds(), ['wanted']);
  });

  test('account switch stays blocked until all sync work finishes', () async {
    cloud.reading = Completer<void>();
    cloud.release = Completer<void>();
    final refresh = app.refreshCloud();
    await cloud.reading!.future;
    try {
      await app.upsert(_item('overlap'));
      expect(
        app.accountActionBusy,
        isTrue,
        reason: 'A prior refresh is still in flight',
      );
    } finally {
      cloud.release!.complete();
      await refresh;
    }
  });

  test(
    'a newly created Free item stays local after cached Basic expires',
    () async {
      app.settings = app.settings.copyWith(planExpiresAt: DateTime(2020));
      expect(app.effectivePlan, PlanTier.free);
      final local = WarrantyItem.fromJson({
        ..._item('local').toJson(),
        'createdOnPlan': 'free',
      });
      await app.upsert(local);
      expect(await savedIds(), contains('local'));
      expect(cloud.remote, isEmpty);
    },
  );

  final before = DateTime(2026, 3, 29);
  final after = DateTime(2026, 3, 30);
  test(
    'tomorrow is one calendar day away across spring DST',
    () {
      expect(_item('dst', expiry: after).remainingDays(now: before), 1);
    },
    skip: before.timeZoneOffset == after.timeZoneOffset
        ? 'Set TZ=Europe/Skopje'
        : false,
  );
}
