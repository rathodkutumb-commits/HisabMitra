import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hisabmitra/app/router/routes.dart';
import 'package:hisabmitra/core/database/app_database.dart';
import 'package:hisabmitra/core/providers.dart';
import 'package:hisabmitra/features/authentication/application/auth_controller.dart';
import 'package:hisabmitra/features/backup/application/backup_providers.dart';
import 'package:hisabmitra/features/family/data/family_repository.dart';
import 'package:hisabmitra/features/groups/data/group_repository.dart';
import 'package:hisabmitra/features/groups/domain/group_models.dart';
import 'package:hisabmitra/features/push/application/push_controller.dart';
import 'package:hisabmitra/features/push/data/push_messaging.dart';
import 'package:hisabmitra/features/reminders/application/notification_service.dart';
import 'package:hisabmitra/features/settings/application/settings_controller.dart';
import 'package:hisabmitra/features/settings/domain/app_preferences.dart';
import 'package:hisabmitra/features/synchronization/application/sync_controller.dart';
import 'package:hisabmitra/features/synchronization/domain/cloud_models.dart';

import '../../helpers/fake_auth_gateway.dart';
import '../../helpers/fake_push.dart';
import '../../helpers/test_db.dart';

void main() {
  late AppDatabase db;
  late FakeAuthGateway cloud;
  late FakePushMessaging messaging;
  late FakePushDeviceGateway server;

  const signedIn = CloudSession(userId: 'user-1', email: 'hemang@example.com');

  ProviderContainer container({
    CloudSession? session = signedIn,
    AppPreferences? startup,
    bool available = true,
  }) {
    cloud = FakeAuthGateway()..session = session;
    final c = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(db),
        cloudGatewayProvider.overrideWithValue(cloud),
        connectivityProvider.overrideWith((ref) => Stream.value(true)),
        syncControllerProvider.overrideWith(CountingSync.new),
        notificationServiceProvider.overrideWith(RecordingNotifications.new),
        pushMessagingProvider.overrideWithValue(
          available ? messaging : const UnavailablePushMessaging(),
        ),
        pushDeviceGatewayProvider.overrideWithValue(server),
        appVersionProvider.overrideWithValue('1.4.0+12'),
        initialPreferencesProvider.overrideWithValue(
          startup ??
              AppPreferences.fromMap(const {})
                  .copyWith(onboardingComplete: true, accountVerified: true),
        ),
      ],
    );
    addTearDown(c.dispose);
    // As the app does: push stays active (a paused provider misses events).
    c.listen(pushControllerProvider, (_, _) {});
    return c;
  }

  setUp(() {
    db = newTestDatabase();
    messaging = FakePushMessaging();
    server = FakePushDeviceGateway();
  });
  tearDown(() => db.close());

  PushController push(ProviderContainer c) =>
      c.read(pushControllerProvider.notifier);
  RecordingNotifications notifications(ProviderContainer c) =>
      c.read(notificationServiceProvider) as RecordingNotifications;
  int syncs(ProviderContainer c) =>
      (c.read(syncControllerProvider.notifier) as CountingSync).calls;
  Future<void> settle(ProviderContainer c) async {
    await pumpEventQueue();
    await push(c).idle;
  }

  Future<void> setPrefs(
    ProviderContainer c,
    AppPreferences Function(AppPreferences) f,
  ) async {
    await c.read(settingsControllerProvider.notifier).update(f);
    await settle(c);
  }

  group('token registration', () {
    test(
      'on app start: token, language, hide amounts and the switch',
      () async {
        final c = container();
        await push(c).start();
        await settle(c);
        expect(server.registrations, hasLength(1));
        final r = server.last;
        expect(r.token, 'token-1');
        expect(r.language, 'en');
        expect(r.hideAmounts, isTrue, reason: 'hide amounts is on by default');
        expect(r.enabled, isTrue, reason: 'group & family updates default on');
        expect(r.deviceId, isNotEmpty);
        expect(notifications(c).channels, ['Group & family updates']);
      },
    );

    test('follows the settings: Gujarati, amounts shown, switch off', () async {
      final c = container();
      await push(c).start();
      await settle(c);

      await setPrefs(c, (p) => p.copyWith(languageCode: 'gu'));
      expect(server.last.language, 'gu');
      // The channel is renamed into the new language.
      expect(notifications(c).channels.last, 'ગ્રુપ અને પરિવારના ફેરફાર');

      await setPrefs(c, (p) => p.copyWith(hideAmountsInNotifications: false));
      expect(server.last.hideAmounts, isFalse);

      await setPrefs(c, (p) => p.copyWith(groupFamilyUpdates: false));
      expect(server.last.enabled, isFalse);

      // Nothing changed: no needless call.
      final calls = server.registrations.length;
      await setPrefs(c, (p) => p.copyWith(palette: p.palette));
      expect(server.registrations, hasLength(calls));
    });

    test('a new token from Firebase is registered', () async {
      final c = container();
      await push(c).start();
      await settle(c);
      messaging.token = 'token-2';
      messaging.refresh.add('token-2');
      await settle(c);
      expect(server.last.token, 'token-2');
    });

    test('signed out: nothing is registered until sign-in', () async {
      final c = container(session: null);
      await push(c).start();
      await settle(c);
      expect(server.registrations, isEmpty);
      expect(messaging.deletedTokens, 1, reason: 'no token stays valid');

      messaging.token = 'token-new';
      cloud.setSession(signedIn);
      await settle(c);
      expect(server.last.token, 'token-new');
    });

    test('no token right now (offline): the server keeps its token', () async {
      messaging.token = null;
      final c = container();
      await push(c).start();
      await settle(c);
      expect(server.registrations, isEmpty);
    });

    test(
      'another account on the same phone registers the same phone',
      () async {
        final c = container();
        await push(c).start();
        await settle(c);
        final phone = server.last.deviceId;

        await c.read(authControllerProvider).signOut();
        expect(server.unregistered, [phone], reason: 'old account forgets it');
        expect(messaging.deletedTokens, 1, reason: 'the token itself is gone');

        messaging.token = 'token-2';
        await c
            .read(settingsControllerProvider.notifier)
            .update((p) => p.copyWith(accountVerified: true));
        cloud.setSession(
          const CloudSession(userId: 'user-2', email: 'sita@example.com'),
        );
        await settle(c);
        // Same phone id: the server moves the row and the token to user-2.
        expect(server.last.deviceId, phone);
        expect(server.last.token, 'token-2');
      },
    );

    test('account deletion deletes the token', () async {
      final c = container();
      await push(c).start();
      await settle(c);
      await c.read(authControllerProvider).deleteAccount();
      expect(cloud.accountDeleted, isTrue);
      expect(messaging.deletedTokens, 1);
    });

    test('without Firebase nothing happens', () async {
      final c = container(available: false);
      expect(c.read(pushControllerProvider).available, isFalse);
      await push(c).start();
      await c.read(authControllerProvider).signOut();
      expect(server.registrations, isEmpty);
      expect(server.unregistered, isEmpty);
    });
  });

  group('messages', () {
    const update = PushMessage(
      title: 'Goa trip',
      body: 'A new expense was added',
      route: 'group:g1',
    );

    test('while the app is open: shown and synced', () async {
      final c = container();
      await push(c).start();
      messaging.foreground.add(update);
      await settle(c);
      expect(notifications(c).shown.single, (
        title: 'Goa trip',
        body: 'A new expense was added',
        route: 'group:g1',
      ));
      expect(syncs(c), 1);
    });

    test('switch off or signed out: synced, not shown', () async {
      final c = container();
      await push(c).start();
      await setPrefs(c, (p) => p.copyWith(groupFamilyUpdates: false));
      messaging.foreground.add(update);
      await settle(c);
      expect(notifications(c).shown, isEmpty);
      expect(syncs(c), 1);

      await setPrefs(
        c,
        (p) => p.copyWith(groupFamilyUpdates: true, accountVerified: false),
      );
      messaging.foreground.add(update);
      await settle(c);
      expect(notifications(c).shown, isEmpty);
    });
  });

  group('tapping an update', () {
    late String familyId;
    late String groupId;

    Future<void> addFamilyAndGroup() async {
      familyId = await FamilyRepository(
        db,
        const Clock(),
        const IdGenerator(),
      ).createFamily(const FamilyDraft(name: 'Ghar'), selfName: 'Hemang');
      groupId = await GroupRepository(db, const Clock(), const IdGenerator())
          .createGroup(
            const GroupDraft(name: 'Goa trip', groupType: GroupType.trip),
            selfName: 'Hemang',
            members: const [],
          );
    }

    String? opened(ProviderContainer c) => c.read(notificationRouteProvider);

    test('opens the group or Family hisab for a member', () async {
      await addFamilyAndGroup();
      final c = container();
      server.members['family:$familyId'] = true;
      server.members['group:$groupId'] = true;
      await push(c).openPayload('family:$familyId');
      expect(opened(c), Routes.familyHome(familyId));
      c.read(notificationRouteProvider.notifier).take();
      await push(c).openPayload('group:$groupId');
      expect(opened(c), Routes.group(groupId));
    });

    test('no longer a member: the app opens as it is', () async {
      await addFamilyAndGroup();
      final c = container();
      server.members['group:$groupId'] = false; // removed (copy still here)
      await push(c).openPayload('group:$groupId');
      expect(opened(c), isNull);
    });

    test('signed out: nothing is opened', () async {
      await addFamilyAndGroup();
      final c = container(session: null);
      server.members['family:$familyId'] = true;
      await push(c).openPayload('family:$familyId');
      expect(opened(c), isNull);
    });

    test('offline: opens only what is already on the phone', () async {
      await addFamilyAndGroup();
      final c = container();
      await push(c).openPayload('family:$familyId');
      expect(opened(c), Routes.familyHome(familyId));
      c.read(notificationRouteProvider.notifier).take();
      await push(c).openPayload('group:unknown');
      expect(opened(c), isNull);
    });

    test('a tap that started the app, or brought it back, opens it', () async {
      await addFamilyAndGroup();
      server.members['family:$familyId'] = true;
      messaging.launchedBy = PushMessage(route: 'family:$familyId');
      final c = container();
      await push(c).start();
      await settle(c);
      expect(opened(c), Routes.familyHome(familyId));

      c.read(notificationRouteProvider.notifier).take();
      server.members['group:$groupId'] = true;
      messaging.opened.add(PushMessage(route: 'group:$groupId'));
      await settle(c);
      expect(opened(c), Routes.group(groupId));
    });

    test(
      'an update shown while the app was open goes through the same checks',
      () async {
        await addFamilyAndGroup();
        final c = container();
        await push(c).start();
        server.members['group:$groupId'] = false;
        notifications(c).handleTap('push:group:$groupId');
        await settle(c);
        expect(opened(c), isNull, reason: 'removed: not opened');

        server.members['group:$groupId'] = true;
        notifications(c).handleTap('push:group:$groupId');
        await settle(c);
        expect(opened(c), Routes.group(groupId));
      },
    );

    test('reminder taps still open directly', () async {
      final c = container();
      await push(c).start();
      notifications(c).handleTap('family:f-1');
      expect(opened(c), Routes.familyHome('f-1'));
    });

    test('nonsense payloads are ignored', () async {
      final c = container();
      for (final p in [null, '', 'group:', 'chat:1', 'nothing']) {
        await push(c).openPayload(p);
      }
      expect(opened(c), isNull);
    });
  });

  group('asking for permission', () {
    test('after the first group or Family hisab: explained once', () async {
      final c = container();
      await push(c).groupOrFamilyStarted();
      expect(c.read(pushControllerProvider).promptRequested, isTrue);

      await push(c).answerPrompt(allow: true);
      expect(notifications(c).permissionRequests, 1);
      expect(c.read(pushControllerProvider).promptRequested, isFalse);
      expect(c.read(settingsControllerProvider).pushPermissionAsked, isTrue);

      await push(c).groupOrFamilyStarted();
      expect(c.read(pushControllerProvider).promptRequested, isFalse);
    });

    test(
      '"Not now" does not open Android\'s dialog and is not asked again',
      () async {
        final c = container();
        await push(c).groupOrFamilyStarted();
        await push(c).answerPrompt(allow: false);
        expect(notifications(c).permissionRequests, 0);
        await push(c).groupOrFamilyStarted();
        expect(c.read(pushControllerProvider).promptRequested, isFalse);
      },
    );

    test('already allowed: nothing to ask', () async {
      final c = container();
      notifications(c).enabled = true;
      await push(c).groupOrFamilyStarted();
      expect(c.read(pushControllerProvider).promptRequested, isFalse);
      expect(c.read(settingsControllerProvider).pushPermissionAsked, isTrue);
    });

    test('existing users with a Family hisab: once on start', () async {
      await FamilyRepository(
        db,
        const Clock(),
        const IdGenerator(),
      ).createFamily(const FamilyDraft(name: 'Ghar'), selfName: 'Hemang');
      final c = container();
      await push(c).checkExistingUser();
      expect(c.read(pushControllerProvider).promptRequested, isTrue);
    });

    test(
      'never on a fresh first launch, nor without a group or family',
      () async {
        await FamilyRepository(
          db,
          const Clock(),
          const IdGenerator(),
        ).createFamily(const FamilyDraft(name: 'Ghar'), selfName: 'Hemang');
        final fresh = container(startup: AppPreferences.fromMap(const {}));
        await push(fresh).checkExistingUser();
        expect(fresh.read(pushControllerProvider).promptRequested, isFalse);
      },
    );

    test('no group or family yet: not asked on start', () async {
      final c = container();
      await push(c).checkExistingUser();
      expect(c.read(pushControllerProvider).promptRequested, isFalse);
    });

    test('without Firebase: never asked', () async {
      final c = container(available: false);
      await push(c).groupOrFamilyStarted();
      expect(c.read(pushControllerProvider).promptRequested, isFalse);
    });
  });
}
