import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:warranty_cave/domain/models.dart';
import 'package:warranty_cave/l10n/app_localizations.dart';
import 'package:warranty_cave/presentation/app_controller.dart';
import 'package:warranty_cave/presentation/screens/add_warranty_screen.dart';
import 'package:warranty_cave/presentation/theme.dart';
import 'plan_edit_access_test.dart' show controllerWith, warranty;
import 'categories_test.dart' show ready;

final l = AppLocalizations(appLocale('en'));

Future<AppController> openForm(
  WidgetTester t, {
  bool expiredPlan = false,
  bool creating = false,
}) async {
  t.view.physicalSize = const Size(390, 800);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  final item = warranty(2, PlanTier.free, expiry: DateTime(2031, 1, 1));
  final app = await controllerWith(
    creating ? [] : [item],
    expiredPlan ? PlanTier.basic : PlanTier.free,
    expiresAt: expiredPlan ? DateTime(2020) : null,
  );
  await ready(app);
  addTearDown(app.dispose);
  await t.pumpWidget(
    ChangeNotifierProvider.value(
      value: app,
      child: MaterialApp(
        theme: buildTheme(),
        locale: appLocale('en'),
        supportedLocales: AppLocalizations.supportedLocales,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          GlobalMaterialLocalizations.delegate,
          GlobalWidgetsLocalizations.delegate,
          GlobalCupertinoLocalizations.delegate,
        ],
        home: AddWarrantyScreen(existing: creating ? null : item),
      ),
    ),
  );
  await t.pumpAndSettle();
  return app;
}

Future<void> showField(WidgetTester t, Finder f) async {
  await t.scrollUntilVisible(f, 230, scrollable: find.byType(Scrollable).first);
  await Scrollable.ensureVisible(t.element(f), alignment: 0.4);
  await t.pumpAndSettle();
}

Future<void> saveForm(WidgetTester t, {bool creating = false}) async {
  final button = find.text(l.text(creating ? 'saveWarranty' : 'save'));
  await showField(t, button);
  await t.tap(button);
  await t.pump();
  await t.pump(const Duration(milliseconds: 500));
  expect(t.takeException(), isNull);
}

void main() {
  for (final price in ['1234,56', '1.234,56', '1,234.56']) {
    testWidgets('preserve price $price or show a validation error', (t) async {
      final app = await openForm(t);
      final field = find.widgetWithText(TextFormField, l.text('purchasePrice'));
      await showField(t, field);
      await t.enterText(field, price);
      await t.testTextInput.receiveAction(TextInputAction.done);
      await t.pumpAndSettle();
      await saveForm(t);
      final saved = find.text(l.text('warrantyUpdated')).evaluate().isNotEmpty;
      expect(
        saved ||
            find
                .byWidgetPredicate(
                  (w) =>
                      w is FormField &&
                      (t.state<FormFieldState>(find.byWidget(w))).hasError,
                )
                .evaluate()
                .isNotEmpty,
        isTrue,
      );
      if (saved) expect(app.items.single.purchasePrice, 1234.56);
    });
  }
  testWidgets('a required product name remains required after scrolling', (
    t,
  ) async {
    final app = await openForm(t, creating: true);
    await t.tap(find.text(l.text('chooseProductType')));
    await t.pumpAndSettle();
    await t.tap(find.widgetWithText(ListTile, l.productLabel('Phone')));
    await t.pumpAndSettle();
    await saveForm(t, creating: true);
    expect(
      app.items,
      isEmpty,
      reason: 'Saved with name "${app.items.firstOrNull?.productName}"',
    );
  });
  testWidgets('scanner icon reflects the effective plan after expiry', (
    t,
  ) async {
    final app = await openForm(t, expiredPlan: true);
    expect(app.effectivePlan, PlanTier.free);
    final button = find.byWidgetPredicate(
      (w) => w is IconButton && w.tooltip == l.text('scanSerial'),
    );
    await showField(t, button);
    final icon = t.widget<IconButton>(button).icon as Icon;
    expect(
      icon.icon,
      Icons.lock_outline_rounded,
      reason:
          'Scanning icon displayed: ${icon.icon == Icons.qr_code_scanner_rounded}',
    );
  });
  testWidgets('expiry before purchase is rejected on save', (t) async {
    final app = await openForm(t);
    final dynamic state = t.state(find.byType(AddWarrantyScreen));
    state.expiryDate = DateTime(2025, 12, 31);
    expect(state.purchaseDate, DateTime(2026, 1, 1));
    await saveForm(t);
    expect(app.items.single.expiryDate, DateTime(2031, 1, 1));
  });
}
