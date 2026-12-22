import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:hisabmitra/app/app.dart';
import 'package:hisabmitra/app/router/routes.dart';
import 'package:hisabmitra/features/dashboard/presentation/dashboard_screen.dart';
import 'package:hisabmitra/features/push/application/push_controller.dart';
import 'package:hisabmitra/features/reminders/application/notification_service.dart';
import 'package:hisabmitra/features/settings/application/settings_controller.dart';
import 'package:hisabmitra/features/settings/domain/app_preferences.dart';
import 'package:hisabmitra/features/synchronization/application/sync_controller.dart';
import 'package:hisabmitra/features/synchronization/domain/cloud_models.dart';

import '../helpers/app_harness.dart';
import '../helpers/fake_auth_gateway.dart';
import '../helpers/fake_push.dart';

void main() {
  late FakePushMessaging messaging;
  late FakePushDeviceGateway server;

  ProviderContainer containerOf(WidgetTester tester) =>
      ProviderScope.containerOf(tester.element(find.byType(HisabMitraApp)));

  /// The app, signed in, with push available (unless [push] is false).
  Future<void> open(
    WidgetTester tester, {
    bool push = true,
    String language = 'en',
    bool updates = true,
  }) async {
    messaging = FakePushMessaging();
    server = FakePushDeviceGateway();
    await pumpHisabMitra(
      tester,
      prefs: AppPreferences.fromMap(const {}).copyWith(
        onboardingComplete: true,
        accountVerified: true,
        initialSyncDone: true,
        languageCode: language,
        groupFamilyUpdates: updates,
      ),
      overrides: [
        cloudGatewayProvider.overrideWithValue(
          FakeAuthGateway()
            ..session = const CloudSession(
              userId: 'user-1',
              email: 'hemang@example.com',
            ),
        ),
        syncControllerProvider.overrideWith(CountingSync.new),
        notificationServiceProvider.overrideWith(RecordingNotifications.new),
        pushDeviceGatewayProvider.overrideWithValue(server),
        if (push) pushMessagingProvider.overrideWithValue(messaging),
      ],
    );
  }

  Future<void> openSettings(WidgetTester tester) async {
    unawaited(
      GoRouter.of(tester.element(find.byType(DashboardScreen)))
          .push(Routes.settings),
    );
    await tester.pumpAndSettle();
  }

  Future<Finder> updatesSwitch(WidgetTester tester) async {
    final f = find.byKey(const Key('settings-group-family-updates'));
    await tester.scrollUntilVisible(
      f,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    return f;
  }

  RecordingNotifications notifications(WidgetTester tester) =>
      containerOf(tester).read(notificationServiceProvider)
          as RecordingNotifications;

  testApp('Group & family updates: on by default, off reaches the server', (
    tester,
  ) async {
    await open(tester);
    await openSettings(tester);
    final toggle = await updatesSwitch(tester);
    expect(
      find.descendant(
        of: toggle,
        matching: find.text('Group & family updates'),
      ),
      findsOneWidget,
    );
    expect(
      find.text('When someone else changes a shared group or Family hisab'),
      findsOneWidget,
    );
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    // The old switch that did nothing is gone.
    expect(find.text('Group settlement reminders'), findsNothing);
    expect(server.last.enabled, isTrue);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await containerOf(tester).read(pushControllerProvider.notifier).idle;
    expect(
      containerOf(tester).read(settingsControllerProvider).groupFamilyUpdates,
      isFalse,
    );
    expect(server.last.enabled, isFalse);
    expect(notifications(tester).permissionRequests, 0);
  });

  testApp('turning updates on asks Android for permission', (tester) async {
    await open(tester, updates: false);
    await openSettings(tester);
    final toggle = await updatesSwitch(tester);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await containerOf(tester).read(pushControllerProvider.notifier).idle;
    expect(notifications(tester).permissionRequests, 1);
    expect(server.last.enabled, isTrue);
  });

  testApp('the switch and the registration in Gujarati', (tester) async {
    await open(tester, language: 'gu');
    await openSettings(tester);
    await updatesSwitch(tester);
    expect(find.text('ગ્રુપ અને પરિવારના ફેરફાર'), findsOneWidget);
    expect(server.last.language, 'gu');
  });

  testApp('without Firebase there is no switch', (tester) async {
    await open(tester, push: false);
    await openSettings(tester);
    await tester.scrollUntilVisible(
      find.text('Hide amounts in notifications'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(
      find.byKey(const Key('settings-group-family-updates')),
      findsNothing,
    );
    expect(server.registrations, isEmpty);
  });

  testApp('after a new group: explained first, then Android asks', (
    tester,
  ) async {
    await open(tester);
    await containerOf(tester)
        .read(pushControllerProvider.notifier)
        .groupOrFamilyStarted();
    await tester.pumpAndSettle();
    expect(find.text('Get group & family updates'), findsOneWidget);
    expect(
      find.textContaining('Amounts stay hidden unless you turn that off'),
      findsOneWidget,
    );
    expect(notifications(tester).permissionRequests, 0);

    await tester.tap(find.byKey(const Key('push-prompt-continue')));
    await tester.pumpAndSettle();
    expect(find.text('Get group & family updates'), findsNothing);
    expect(notifications(tester).permissionRequests, 1);
    expect(
      containerOf(tester).read(settingsControllerProvider).pushPermissionAsked,
      isTrue,
    );
  });

  testApp('"Not now" closes it without Android\'s dialog', (tester) async {
    await open(tester, language: 'gu');
    await containerOf(tester)
        .read(pushControllerProvider.notifier)
        .groupOrFamilyStarted();
    await tester.pumpAndSettle();
    expect(find.text('ગ્રુપ અને પરિવારના ફેરફાર જાણો'), findsOneWidget);
    await tester.tap(find.byKey(const Key('push-prompt-not-now')));
    await tester.pumpAndSettle();
    expect(find.text('ગ્રુપ અને પરિવારના ફેરફાર જાણો'), findsNothing);
    expect(notifications(tester).permissionRequests, 0);
    expect(
      containerOf(tester).read(settingsControllerProvider).pushPermissionAsked,
      isTrue,
    );
  });
}
