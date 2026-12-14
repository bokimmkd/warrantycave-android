import '../domain/category_entry.dart';
import '../domain/category_catalog.dart';
import 'dart:async';
import 'dart:io';

import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart';
import 'package:uuid/uuid.dart';

import '../data/firebase_services.dart';
import '../data/services.dart';
import '../data/account_local_store.dart';
import '../data/usage_analytics.dart';
import '../data/play_review.dart';
import '../data/login_timing.dart';
import '../domain/models.dart';

class AppController extends ChangeNotifier {
  static const _plusTestAccounts = {'bokimk.ap@gmail.com'};

  AppController({
    required this.storage,
    required this.photos,
    required this.notifications,
    required this.subscriptions,
    this.accounts,
    this.cloud,
    this.analytics,
    this.reviews,
  });

  final LocalStorageService storage;
  final PhotoStorageService photos;
  final NotificationService notifications;
  final SubscriptionService subscriptions;
  final FirebaseAccountService? accounts;
  final FirebaseCloudService? cloud;
  final UsageAnalytics? analytics;
  final PlayReview? reviews;
  final Set<String> _committedWarrantyIds = {};
  bool deferredServicesReady = false;
  bool _disposed = false;
  final _uuid = const Uuid();

  List<WarrantyItem> items = [];
  AppSettings settings = const AppSettings();
  bool loading = true;
  bool accountBusy = false;
  String? loginStatusKey;

  Future<T> _loginStage<T>(String key, Future<T> Function() action) async {
    loginStatusKey = key;
    notifyListeners();
    return timeLoginStage(key, action);
  }
  int _localWrites = 0;
  int _backgroundOperations = 0;
  bool get accountActionBusy => accountBusy || cloudSyncing || billingBusy || smartScanBusy || _localWrites > 0 || _backgroundOperations > 0;

  int _cloudOperations = 0;
  bool get cloudSyncing => _cloudOperations > 0;
  int _generation = 0;
  Future<void> _writeTail = Future<void>.value();

  // Serialize local mutations and upload acknowledgements. A remote read
  // may run in parallel but must not commit across a newer local mutation.
  Future<T> _serialized<T>(Future<T> Function() operation) {
    final task = _writeTail.then((_) => operation());
    _writeTail = task.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return task;
  }

  Future<T> _mutate<T>(Future<T> Function() operation) async {
    if (accountBusy || loadError != null) throw StateError('account-busy');
    _localWrites++;
    _generation++;
    try {
      return await _serialized(operation);
    } finally {
      _localWrites--;
      notifyListeners();
    }
  }

  bool _cloudBootstrapPending = true;
  DateTime? lastCloudSync;
  String? loadError;
  String? cloudError;
  bool smartScanBusy = false;
  bool billingBusy = false;
  bool billingAvailable = false;
  String? billingError;
  StreamSubscription<BillingUpdate>? _billingSubscription;

  User? get user => accounts?.currentUser;
  bool get accountEnabled => accounts != null && cloud != null;
  bool get signedIn => user != null;
  bool get emailVerified => user?.emailVerified ?? false;
  bool get usesPassword => accounts?.usesPassword ?? false;
  String get accountEmail => user?.email ?? settings.email;

  bool get _isPlusTester =>
      _plusTestAccounts.contains((user?.email ?? '').trim().toLowerCase());

  Future<void> initialize() async {
    loading = true;
    notifyListeners();
    try {
      loadError = null;
      final loaded = storage is AccountLocalStore
          ? await (storage as AccountLocalStore).activate(user?.uid, email: user?.email)
          : await storage.load();
      items = loaded.$1;
      _committedWarrantyIds.addAll(items.map((item) => item.id));
      await reviews?.observe(items.length, existingAccount: signedIn);
      settings = loaded.$2;
      _billingSubscription ??= subscriptions.updates.listen(
        _handleBillingUpdate,
      );
    } catch (error) {
      loadError = error.toString();
    } finally {
      loading = false;
      notifyListeners();
    }
    // Local data is enough to render the app. Billing, cloud and notification
    // plugins continue after the first useful frame instead of blocking it.
    if (loadError == null) unawaited(_initializeDeferredServices());
  }

  Future<void> _initializeDeferredServices() async {
    try {
      await subscriptions.initialize();
      billingAvailable = subscriptions.isAvailable;
      billingError = subscriptions.setupError;
      notifyListeners();
    } catch (error) {
      billingError = error.toString();
      notifyListeners();
    }
    if (signedIn && emailVerified && !accountBusy) await _syncForUser();
    try {
      if (signedIn && emailVerified && !accountBusy) await subscriptions.restorePurchases();
    } catch (error) {
      billingError = error.toString();
      notifyListeners();
    }
    try {
      await notifications.initialize();
      // A concurrent login schedules its own account after activation.
      if (!accountBusy) {
      _backgroundOperations++;
      try {
      for (final item in items) {
        await notifications.scheduleFor(item, settings);
      }
      } finally { _backgroundOperations--; }
      }
    } catch (error) {
      debugPrint('Deferred notification setup failed: $error');
    }
    deferredServicesReady = true;
    notifyListeners();
  }

  PlanTier get effectivePlan {
    if (accountEnabled && (!signedIn || !emailVerified)) return PlanTier.free;
    if (_isPlusTester) return PlanTier.plus;
    final expiresAt = settings.planExpiresAt;
    if (settings.plan != PlanTier.free &&
        expiresAt != null &&
        !expiresAt.isAfter(DateTime.now())) {
      return PlanTier.free;
    }
    return settings.plan;
  }

  int get countedItemCount => items.where((item) => !item.isArchived()).length;

  bool get canAdd => subscriptions.canAddItem(effectivePlan, countedItemCount);
  bool canEditItem(WarrantyItem item) =>
      !item.isArchived() &&
      countedItemCount <= effectivePlan.itemLimit &&
      effectivePlan.index >= item.createdOnPlan.index;
  String billingPrice(PlanTier tier) => subscriptions.priceFor(tier);
  String newId() => _uuid.v4();

  Future<void> purchasePlan(PlanTier tier) async {
    if (accountBusy || loadError != null) throw StateError('account-busy');
    if (tier == PlanTier.free) return;
    if (!signedIn || !emailVerified || cloud == null) {
      throw StateError('verified-account-required');
    }
    billingError = null;
    billingBusy = true;
    notifyListeners();
    bool launched;
    try {
      // Promotional access alone does not imply an owned Play subscription.
      final paid = settings.paidExpiresAt?.isAfter(DateTime.now()) ?? false;
      launched = await subscriptions.purchase(tier,
          currentPlan: paid ? effectivePlan : PlanTier.free);
    } catch (error) {
      billingBusy = false;
      billingError = error.toString();
      notifyListeners();
      rethrow;
    }
    if (!launched) {
      billingBusy = false;
      billingError =
          subscriptions.setupError ?? 'Google Play Billing is unavailable.';
      notifyListeners();
      throw StateError(billingError!);
    }
  }

  Future<void> restorePurchases() async {
    if (accountBusy || loadError != null) throw StateError('account-busy');
    if (!signedIn || !emailVerified || cloud == null) {
      throw StateError('verified-account-required');
    }
    billingError = null;
    billingBusy = true;
    notifyListeners();
    try {
      await subscriptions.restorePurchases().timeout(
        const Duration(seconds: 18),
      );
    } on TimeoutException {
      billingError = 'Google Play did not respond. Please try again.';
      rethrow;
    } catch (error) {
      billingError = error.toString();
      rethrow;
    } finally {
      // Google Play sends restored purchases through the update stream, but it
      // sends no event when there is nothing to restore. Always release the UI.
      billingBusy = false;
      notifyListeners();
    }
  }

  Future<void> _handleBillingUpdate(BillingUpdate update) async {
    if (update.status == BillingUpdateStatus.pending) {
      billingBusy = true;
      billingError = null;
      notifyListeners();
      return;
    }
    if (update.status == BillingUpdateStatus.canceled) {
      billingBusy = false;
      notifyListeners();
      return;
    }
    if (update.status == BillingUpdateStatus.error) {
      billingBusy = false;
      billingError = update.error ?? 'Google Play purchase failed.';
      notifyListeners();
      return;
    }
    final token = update.purchaseToken;
    final productId = update.productId;
    if (!signedIn || !emailVerified || cloud == null) {
      billingBusy = false;
      billingError = 'Sign in with a verified account to restore this plan.';
      notifyListeners();
      return;
    }
    if (token == null || token.isEmpty || productId == null) {
      billingBusy = false;
      billingError = 'Google Play did not return a valid purchase token.';
      notifyListeners();
      return;
    }
    if (accountBusy) return; // Restore is retried after the account switch commits.
    billingBusy = true;
    _backgroundOperations++;
    notifyListeners();
    try {
      final entitlement = await cloud!.confirmPlayPurchase(
        productId: productId,
        purchaseToken: token,
      );
      await subscriptions.completePurchase(token);
      settings = settings.copyWith(
        plan: _isPlusTester ? PlanTier.plus : entitlement.plan,
        planExpiresAt: entitlement.expiresAt,
        clearPlanExpiry: entitlement.expiresAt == null,
        paidExpiresAt: entitlement.paidExpiresAt,
        referralPlusUntil: entitlement.referralPlusUntil,
        nextBillingAt: entitlement.nextBillingAt,
        updateSubscriptionDates: true,
      );
      await storage.save(items, settings);
      billingError = null;
      if (settings.plan.hasCloud) await _syncForUser();
    } catch (error) {
      billingError = error.toString();
    } finally {
      _backgroundOperations--;
      billingBusy = false;
      notifyListeners();
    }
  }

  Future<void> upsert(WarrantyItem item) => _mutate(() => _upsert(item));

  Future<void> _upsert(WarrantyItem item) async {
    item = normalizeItemCategory(item, settings);
    final index = items.indexWhere((entry) => entry.id == item.id);
    final updated = [...items];
    if (signedIn) {
      item = WarrantyItem.fromJson({...item.toJson(), 'syncRevision': _uuid.v4()});
    }
    if (index >= 0) _committedWarrantyIds.add(item.id);
    final removedPhotos = <String>[];
    if (index < 0) {
      if (!canAdd) throw StateError('plan_limit');
      if (item.createdOnPlan != effectivePlan) {
        throw StateError('plan_changed');
      }
      updated.add(item);
    } else {
      final previous = items[index];
      if (!canEditItem(previous)) throw StateError('plan_edit_locked');
      if (item.createdOnPlan != previous.createdOnPlan) {
        throw StateError('plan_origin_immutable');
      }
      removedPhotos.addAll(
        [
          if (previous.productPhoto != null) previous.productPhoto!,
          ...previous.receiptPhotos,
          ...previous.warrantyPhotos,
        ].where(
          (path) => ![
            if (item.productPhoto != null) item.productPhoto!,
            ...item.receiptPhotos,
            ...item.warrantyPhotos,
          ].contains(path),
        ),
      );
      updated[index] = item;
    }
    final draft = settings.copyWith(
      syncedWarrantyIds: settings.syncedWarrantyIds.where((id) => id != item.id).toList(),
    );
    await storage.save(updated, draft);
    items = updated;
    settings = draft;
    notifyListeners();
    if (_committedWarrantyIds.add(item.id)) {
      unawaited(analytics?.warrantyCreated() ?? Future<void>.value());
    }
    try {
      for (final path in removedPhotos) { await photos.delete(path); }
    } catch (error) { debugPrint('Deferred photo cleanup failed: $error'); }
    try {
      await notifications.scheduleFor(item, settings);
    } catch (error) { debugPrint('Reminder setup failed: $error'); }
    await _cloudAction(() async {
      await cloud!.saveItem(user!.uid, item);
      await _acknowledge([item.id]);
    });
  }

  Future<void> _acknowledge(Iterable<String> ids) async {
    final next = settings.copyWith(
      syncedWarrantyIds: {...settings.syncedWarrantyIds, ...ids}.toList(),
    );
    await storage.save(items, next);
    settings = next;
  }

  Future<bool> delete(WarrantyItem item) => _mutate(() => _delete(item));

  Future<bool> _delete(WarrantyItem item) async {
    // For cloud-backed plans, delete the remote record first. Removing the
    // local copy while the cloud delete is still pending (or has failed)
    // allows the next refresh to download the item again.
    if (signedIn && emailVerified && cloud != null && effectivePlan.hasCloud) {
      cloudError = null;
      _cloudOperations++;
      notifyListeners();
      try {
        await cloud!.deleteItem(user!.uid, item.id);
        lastCloudSync = DateTime.now();
      } catch (error) {
        cloudError = error.toString();
        return false;
      } finally {
        _cloudOperations--;
        notifyListeners();
      }
    }
    final updated = items.where((entry) => entry.id != item.id).toList();
    final pending = {...settings.pendingCloudDeletionIds};
    if (signedIn && settings.cloudOwnerUid == user!.uid && !effectivePlan.hasCloud) {
      pending.add(item.id);
    }
    final next = settings.copyWith(
      pendingCloudDeletionIds: pending.toList(),
      syncedWarrantyIds: settings.syncedWarrantyIds.where((id) => id != item.id).toList(),
    );
    await storage.save(updated, next);
    items = updated;
    settings = next;
    try { await notifications.cancelFor(item.id); }
    catch (error) { debugPrint('Reminder removal failed: $error'); }
    for (final path in [
      if (item.productPhoto != null) item.productPhoto!,
      ...item.receiptPhotos,
      ...item.warrantyPhotos,
    ])
      try { await photos.delete(path); }
      catch (error) { debugPrint('Photo cleanup failed: $error'); }
    return true;
  }

  Future<String?> addPhoto({
    required String itemId,
    required String kind,
    required ImageSource source,
  }) => photos.capture(source, itemId, kind);

  Future<void> updateSettings(AppSettings value) =>
      _mutate(() => _updateSettings(value));

  Future<void> _updateSettings(AppSettings value) async {
    final next = value.copyWith(
      syncedWarrantyIds: settings.syncedWarrantyIds,
      pendingCloudDeletionIds: settings.pendingCloudDeletionIds,
    );
    await storage.save(items, next);
    settings = next;
    notifyListeners();
    for (final item in items) await notifications.scheduleFor(item, settings);
    await _cloudAction(() => cloud!.saveProfile(user!.uid, settings));
  }

  /// Commit metadata and reclassified warranties in one local snapshot. A
  /// permanent replacement alias also repairs stale cloud/older-client records.
  Future<String> saveCategory({String? id, required String name, String? replacement}) async {
    if (accountActionBusy || loadError != null) throw StateError('account-busy');
    final label = name.trim();
    if (label.isEmpty || label.length > 80) throw const FormatException('category-name');
    final key = id ?? 'user:${_uuid.v4()}';
    if (settings.categories[key]?.deleted ?? false) throw StateError('category-deleted');
    if (replacement != null) {
      if (key == 'Other' || replacement == key ||
          !categoryIds(settings, items).contains(replacement)) {
        throw const FormatException('category-replacement');
      }
    }
    return _mutate(() async {
      final latest = settings.categories.values.fold<int>(0, (n, e) {
        final stamp = int.tryParse(e.revision.split(':').first) ?? 0;
        return stamp > n ? stamp : n;
      });
      final now = DateTime.now().microsecondsSinceEpoch;
      final revision = '${(now > latest ? now : latest + 1).toString().padLeft(20, '0')}:${_uuid.v4()}';
      var next = settings.copyWith(categories: {...settings.categories,
        key: CategoryEntry(name: label, revision: revision, replacement: replacement),
      });
      final updated = items.map((e) => normalizeItemCategory(e, next)).toList();
      final changed = updated.where((e) => items.any((old) => old.id == e.id && old.productType != e.productType)).toList();
      final changedIds = changed.map((e) => e.id).toSet();
      next = next.copyWith(syncedWarrantyIds:
          next.syncedWarrantyIds.where((id) => !changedIds.contains(id)).toList());
      await storage.save(updated, next);
      items = updated;
      settings = next;
      notifyListeners();
      await _cloudAction(() async {
        await cloud!.saveProfile(user!.uid, settings);
        for (final item in changed) { await cloud!.saveItem(user!.uid, item); }
        if (changedIds.isNotEmpty) await _acknowledge(changedIds);
      });
      // An offline metadata edit must be retried before a cloud-only refresh.
      if (cloudError != null) _cloudBootstrapPending = true;
      return key;
    });
  }

  Future<void> _activateAccount({bool claimGuest = false}) async {
    final previous = List<WarrantyItem>.of(items);
    try {
      if (storage is AccountLocalStore) {
        final result = await (storage as AccountLocalStore).activate(
          user?.uid, email: user?.email, claimGuest: claimGuest,
        );
        items = result.$1;
        settings = result.$2;
      }
      _committedWarrantyIds..clear()..addAll(items.map((e) => e.id));
      _cloudBootstrapPending = true;
      lastCloudSync = null;
      cloudError = null;
      billingError = null;
    } catch (error) {
      // Authentication may already have changed. Never render the old owner's
      // records under the new identity if the atomic disk switch failed.
      loadError = error.toString();
      rethrow;
    }
    try {
      for (final item in previous) { await notifications.cancelFor(item.id); }
      for (final item in items) { await notifications.scheduleFor(item, settings); }
    } catch (error) { debugPrint('Account reminder scheduling failed: $error'); }
  }

  Future<void> _authenticate(Future<void> Function() action, {Future<void> Function()? configure, String initialStatus = 'pleaseWait'}) async {
    if (accountActionBusy) throw StateError('account-busy');
    accountBusy = true;
    notifyListeners();
    final previousUid = user?.uid;
    try {
      await timeLoginStage('local.persist', () => storage.save(items, settings));
      try {
        await _loginStage(initialStatus, action);
      } finally {
        // Creating Auth can succeed even when its verification email fails.
        // Bind the correct local vault in that case too.
        if (user?.uid != previousUid) {
          await _loginStage('authLocal', () => _activateAccount(claimGuest: previousUid == null));
          if (signedIn) await configure?.call();
        }
      }
      if (signedIn && emailVerified) await _loginStage('authCloud', _syncForUser);
    } finally {
      accountBusy = false;
      loginStatusKey = null;
      notifyListeners();
    }
    if (signedIn && emailVerified) {
      try {
        await _loginStage('restoringPurchases', restorePurchases);
      } catch (_) { /* Login remains valid offline. */ }
      finally { loginStatusKey = null; notifyListeners(); }
    }
  }

  Future<void> createAccount({
    required String firstName, required String lastName,
    required String email, required String password, String referralCode = '',
  }) async {
    final normalizedReferral = ReferralPolicy.normalize(referralCode);
    if (normalizedReferral.isNotEmpty && !ReferralPolicy.isValid(normalizedReferral)) {
      throw const FormatException('invalid-referral-code');
    }
    await _authenticate(() async {
      await accounts!.createAccount(email: email.trim(), password: password,
        displayName: '$firstName $lastName'.trim());
    }, configure: () async {
    settings = settings.copyWith(firstName: firstName.trim(), lastName: lastName.trim(),
      email: email.trim(), referralCode: ReferralPolicy.codeForUser(user!.uid),
      pendingReferralCode: normalizedReferral);
    await _persist();
    await cloud?.registerReferralSignup(uid: user!.uid,
      ownCode: settings.referralCode, invitedByCode: normalizedReferral, email: email.trim());
    });
  }

  Future<void> signIn(String email, String password) => _authenticate(() async {
    await accounts!.signIn(email.trim(), password);
  });

  Future<void> signInWithGoogle() => _authenticate(() async {
    await accounts!.signInWithGoogle();
  }, initialStatus: 'authGoogle');

  Future<void> sendPasswordReset(String email) =>
      accounts!.resetPassword(email.trim());
  Future<void> resendVerification() => accounts!.resendVerification();

  Future<bool> checkVerification() async {
    if (accountActionBusy) throw StateError('account-busy');
    accountBusy = true;
    notifyListeners();
    var verified = false;
    try {
      verified = await accounts!.reloadVerification();
      if (verified) await _syncForUser();
    } finally { accountBusy = false; notifyListeners(); }
    if (verified) {
      try { await restorePurchases(); } catch (_) { /* Verification succeeded. */ }
    }
    return verified;
  }

  Future<void> signOut() async {
    if (accountActionBusy) throw StateError('account-busy');
    accountBusy = true;
    notifyListeners();
    try {
      await storage.save(items, settings);
      try { await accounts!.signOut(); }
      finally { if (!signedIn) await _activateAccount(); }
    } finally { accountBusy = false; notifyListeners(); }
  }

  Future<void> deleteAccount({String? password}) async {
    if (accountActionBusy) throw StateError('account-busy');
    accountBusy = true;
    notifyListeners();
    final uid = user!.uid;
    final oldItems = List<WarrantyItem>.of(items);
    try {
      await accounts!.reauthenticate(password: password);
      await cloud!.deleteUserData(uid);
      await accounts!.deleteCurrentUser();
      if (storage is AccountLocalStore) {
        await (storage as AccountLocalStore).removeAccount(uid);
        await _activateAccount();
      } else {
        items = [];
        settings = AppSettings(onboardingComplete: settings.onboardingComplete);
        await _persist();
      }
      for (final item in oldItems) {
        await notifications.cancelFor(item.id);
        for (final path in [if (item.productPhoto != null) item.productPhoto!,
          ...item.receiptPhotos, ...item.warrantyPhotos]) {
          await photos.delete(path);
        }
      }
    } catch (error) {
      if (!signedIn) loadError = error.toString();
      rethrow;
    } finally { accountBusy = false; notifyListeners(); }
  }

  Future<bool> requestNotificationPermission() async {
    final granted = await notifications.requestPermission();
    if (granted) {
      settings = settings.copyWith(notificationConsentGranted: true);
      await _persist();
      for (final item in items) {
        await notifications.scheduleFor(item, settings);
      }
    }
    return granted;
  }

  Future<void> completeOnboarding() =>
      updateSettings(settings.copyWith(onboardingComplete: true));

  Future<void> _syncForUser() async {
    if (!signedIn || !emailVerified || cloud == null || cloudSyncing) return;
    _cloudOperations++;
    notifyListeners();
    try { await _serialized(_syncForUserData); }
    finally { _cloudOperations--; notifyListeners(); }
  }

  Future<void> _syncForUserData() async {
    final ownCode = ReferralPolicy.codeForUser(user!.uid);
    if (settings.referralCode != ownCode) {
      settings = settings.copyWith(referralCode: ownCode);
      await storage.save(items, settings);
    }
    try {
      await cloud!.registerReferralSignup(
        uid: user!.uid,
        ownCode: ownCode,
        invitedByCode: settings.pendingReferralCode,
        email: user?.email ?? settings.email,
      );
    } catch (error) {
      cloudError = error.toString();
    }
    try {
      final entitlement = await cloud!.getEntitlements();
      settings = settings.copyWith(
        plan: _isPlusTester ? PlanTier.plus : entitlement.plan,
        smartScanCredits: entitlement.smartScanCredits,
        planExpiresAt: entitlement.expiresAt,
        clearPlanExpiry: entitlement.expiresAt == null,
        paidExpiresAt: entitlement.paidExpiresAt,
        referralPlusUntil: entitlement.referralPlusUntil,
        nextBillingAt: entitlement.nextBillingAt,
        updateSubscriptionDates: true,
      );
      await storage.save(items, settings);
    } catch (error) {
      if (_isPlusTester) {
        settings = settings.copyWith(
          plan: PlanTier.plus,
          smartScanCredits: 999,
        );
        await storage.save(items, settings);
      } else {
        cloudError = error.toString();
      }
    }
    if (!effectivePlan.hasCloud) return;
    cloudError = null;
    try {
      settings = settings.copyWith(email: user?.email ?? settings.email);
      await _flushPendingCloudDeletions();
      await _bootstrap(user!.uid);
    } catch (error) {
      cloudError = error.toString();
    }
  }

  List<WarrantyItem> get _pendingItems {
    final confirmed = settings.syncedWarrantyIds.toSet();
    return items.where((item) => !confirmed.contains(item.id)).toList();
  }

  // Only send changes that were not previously acknowledged. A clean
  // local cache must never override another device's edit or deletion.
  Future<void> _bootstrap(String uid) async {
    final result = await cloud!.bootstrap(uid, _pendingItems, settings);
    await _acceptSnapshot(uid, result);
  }

  Future<void> _acceptSnapshot(String uid, CloudBootstrapResult result) async {
    if (user?.uid != uid || !effectivePlan.hasCloud) return;
    final old = {for (final item in items) item.id: item};
    final updated = result.items.map((remote) {
      final local = old.remove(remote.id);
      // Keep device photo paths for the same revision when available.
      if (local != null && local.syncRevision != null &&
          local.syncRevision == remote.syncRevision &&
          local.productType == remote.productType &&
          [if (local.productPhoto != null) local.productPhoto!,
            ...local.receiptPhotos, ...local.warrantyPhotos].every(photoExists)) {
        return local;
      }
      return remote;
    }).toList();
    final next = result.settings.copyWith(
      email: user?.email ?? settings.email,
      plan: _isPlusTester ? PlanTier.plus : result.settings.plan,
      syncedWarrantyIds: updated.map((item) => item.id).toList(),
    );
    await storage.save(updated, next);
    items = updated;
    settings = next;
    _cloudBootstrapPending = false;
    lastCloudSync = DateTime.now();
    for (final id in old.keys) { await notifications.cancelFor(id); }
    for (final item in items) { await notifications.scheduleFor(item, settings); }
  }

  Future<void> refreshCloud() async {
    if (!signedIn || !emailVerified || cloud == null || accountBusy ||
        _localWrites > 0 || cloudSyncing || billingBusy) return;
    if (!effectivePlan.hasCloud) {
      cloudError = 'Cloud sync is available on Basic and Plus plans.';
      notifyListeners();
      return;
    }
    final uid = user!.uid;
    final generation = _generation;
    bool current() => user?.uid == uid && generation == _generation;
    _cloudOperations++;
    cloudError = null;
    notifyListeners();
    try {
      final entitlement = await cloud!.getEntitlements();
      final needsRemoteRead = await _serialized(() async {
        if (!current()) return false;
        final next = settings.copyWith(
          plan: _isPlusTester ? PlanTier.plus : entitlement.plan,
          smartScanCredits: entitlement.smartScanCredits,
          planExpiresAt: entitlement.expiresAt,
          clearPlanExpiry: entitlement.expiresAt == null,
          paidExpiresAt: entitlement.paidExpiresAt,
          referralPlusUntil: entitlement.referralPlusUntil,
          nextBillingAt: entitlement.nextBillingAt,
          updateSubscriptionDates: true,
        );
        await storage.save(items, next);
        settings = next;
        if (!effectivePlan.hasCloud) return false;
        await _flushPendingCloudDeletions();
        if (_cloudBootstrapPending || _pendingItems.isNotEmpty) {
          await _bootstrap(uid);
          return false;
        }
        return true;
      });
      if (!needsRemoteRead || !current()) return;
      final result = await cloud!.refresh(uid, settings);
      await _serialized(() async {
        if (current()) await _acceptSnapshot(uid, result);
      });
    } catch (error) {
      if (current()) cloudError = error.toString();
    } finally {
      _cloudOperations--;
      notifyListeners();
    }
  }

  Future<void> redeemFounderCode(String code) async {
    if (accountActionBusy) throw StateError('account-busy');
    _localWrites++;
    try { await _redeemFounderCode(code); } finally { _localWrites--; notifyListeners(); }
  }

  Future<void> _redeemFounderCode(String code) async {
    if (!signedIn || !emailVerified || cloud == null) {
      throw StateError('verified-account-required');
    }
    final result = await cloud!.redeemFounderCode(code);
    settings = settings.copyWith(
      plan: result.plan,
      planExpiresAt: result.expiresAt,
    );
    await storage.save(items, settings);
    await _syncForUser();
    notifyListeners();
  }

  Future<ScanSuggestion> smartScanReceipt(String localImagePath) async {
    if (accountBusy || loadError != null) throw StateError('account-busy');
    if (!signedIn || !emailVerified || cloud == null) {
      throw StateError('verified-account-required');
    }
    if (settings.smartScanCredits < 1 && !_isPlusTester) {
      throw StateError('no-scan-credits');
    }
    smartScanBusy = true;
    notifyListeners();
    try {
      final suggestion = await cloud!.smartScanReceipt(localImagePath);
      if (suggestion.remainingCredits != null) {
        settings = settings.copyWith(
          smartScanCredits: suggestion.remainingCredits,
        );
        await storage.save(items, settings);
      }
      return suggestion;
    } finally {
      smartScanBusy = false;
      notifyListeners();
    }
  }

  Future<void> _flushPendingCloudDeletions() async {
    if (cloud == null || !signedIn || settings.cloudOwnerUid != user!.uid)
      return;
    for (final id in List<String>.of(settings.pendingCloudDeletionIds)) {
      // Keep each ID on disk until its cloud deletion succeeds. A failed
      // deletion aborts refresh so a stale record is never downloaded again.
      await cloud!.deleteItem(user!.uid, id);
      settings = settings.copyWith(
        pendingCloudDeletionIds: settings.pendingCloudDeletionIds
            .where((pending) => pending != id)
            .toList(),
      );
      await storage.save(items, settings);
    }
  }

  Future<void> _cloudAction(Future<void> Function() action) async {
    if (!signedIn ||
        !emailVerified ||
        cloud == null ||
        !effectivePlan.hasCloud) {
      return;
    }
    try {
      cloudError = null;
      _cloudOperations++;
      notifyListeners();
      await action();
      lastCloudSync = DateTime.now();
    } catch (error) {
      cloudError = error.toString();
    } finally {
      _cloudOperations--;
      notifyListeners();
    }
  }

  Future<void> _persist() async {
    await storage.save(items, settings);
    notifyListeners();
  }

  int countFor(WarrantyStatus status) => items
      .where(
        (item) =>
            item.status(thresholdDays: settings.expiringThresholdDays) ==
            status,
      )
      .length;
  bool photoExists(String path) =>
      path.startsWith('https://') || File(path).existsSync();

  @override
  void notifyListeners() {
    // Startup/billing/cloud futures can finish after the provider is removed.
    if (!_disposed) super.notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    final billingSubscription = _billingSubscription;
    if (billingSubscription != null) {
      unawaited(billingSubscription.cancel());
    }
    unawaited(subscriptions.dispose());
    super.dispose();
  }
}
