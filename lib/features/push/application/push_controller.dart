import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer, Locale;

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show Supabase;

import '../../../core/device/device_id.dart';
import '../../../core/providers.dart';
import '../../../core/security/safe_logger.dart';
import '../../../l10n/app_localizations.dart';
import '../../backup/application/backup_providers.dart';
import '../../reminders/application/notification_service.dart';
import '../../reminders/domain/notification_route.dart';
import '../../settings/application/settings_controller.dart';
import '../../synchronization/application/sync_controller.dart';
import '../../synchronization/data/supabase_cloud_gateway.dart';
import '../data/push_device_gateway.dart';
import '../data/push_messaging.dart';

final pushMessagingProvider = Provider<PushMessaging>(
  (ref) => FirebasePushMessaging.isInitialized
      ? const FirebasePushMessaging()
      : const UnavailablePushMessaging(),
);

final pushDeviceGatewayProvider = Provider<PushDeviceGateway>(
  (ref) => SupabaseCloudGateway.isInitialized
      ? SupabasePushDeviceGateway(Supabase.instance.client)
      : const NotConfiguredPushDeviceGateway(),
);

@immutable
class PushState {
  const PushState({this.available = false, this.promptRequested = false});

  /// Push works in this build (Firebase configured).
  final bool available;

  /// The shell should explain and ask for notification permission now.
  final bool promptRequested;

  PushState copyWith({bool? promptRequested}) => PushState(
    available: available,
    promptRequested: promptRequested ?? this.promptRequested,
  );
}

/// Group & family updates on this phone.
///
/// * Registers the push token with the language, "hide amounts" and the
///   on/off switch for the signed-in account: on app start, after sign-in,
///   when the token changes and when those settings change.
/// * Shows an update that arrives while the app is open, and syncs.
/// * Opens a tapped update's group / Family hisab only for a signed-in
///   member; otherwise the app opens as it is.
/// * Removes the token on sign-out and account deletion.
///
/// Who receives what is decided on the server; nothing here can widen it.
class PushController extends Notifier<PushState> {
  var _started = false;
  final _subs = <StreamSubscription<Object?>>[];
  ReceivePort? _wake;
  NotificationService? _notifications;

  /// What the server has for this phone (this run of the app).
  String? _registered;
  Future<void> _queue = Future.value();

  /// Completes when the registrations asked for so far are done.
  @visibleForTesting
  Future<void> get idle => _queue;

  PushMessaging get _messaging => ref.read(pushMessagingProvider);
  PushDeviceGateway get _gateway => ref.read(pushDeviceGatewayProvider);

  @override
  PushState build() {
    final available = ref.watch(pushMessagingProvider).isAvailable;
    ref.listen(cloudSessionProvider, (_, _) => _register());
    ref.listen(
      settingsControllerProvider.select(
        (p) => (
          p.languageCode,
          p.hideAmountsInNotifications,
          p.groupFamilyUpdates,
          p.accountVerified,
        ),
      ),
      (previous, next) {
        if (_started && previous?.$1 != next.$1) unawaited(_ensureChannel());
        _register();
      },
    );
    ref.onDispose(_stop);
    return PushState(available: available);
  }

  /// Starts push for this run of the app; does nothing without Firebase or
  /// when already started.
  Future<void> start() async {
    if (_started || !state.available) return;
    _started = true;
    final notifications = ref.read(notificationServiceProvider);
    _notifications = notifications;
    notifications.onPushTap = (route) => unawaited(openPayload(route));
    await _ensureChannel();
    final m = _messaging;
    _subs
      ..add(m.onTokenRefresh.listen((_) => _register(force: true)))
      ..add(m.onForegroundMessage.listen((msg) => unawaited(_received(msg))))
      ..add(m.onOpenedApp.listen((msg) => unawaited(openPayload(msg.route))));
    _listenForWake();
    final initial = await m.initialMessage();
    if (!ref.mounted) return;
    if (initial != null) unawaited(openPayload(initial.route));
    // Signed out (maybe offline when it happened): no token may stay
    // valid for this phone.
    if (_signedInUser == null) unawaited(_deleteToken());
    _register();
  }

  // ---------------------------------------------------------- registration

  String? get _signedInUser {
    final cloud = ref.read(cloudGatewayProvider);
    if (!cloud.isConfigured) return null;
    final uid = cloud.currentSession?.userId;
    if (uid == null || !ref.read(settingsControllerProvider).accountVerified) {
      return null;
    }
    return uid;
  }

  Future<String> _deviceId() => readDeviceId(
    ref.read(appDatabaseProvider),
    ref.read(idGeneratorProvider),
    ref.read(clockProvider),
  );

  void _register({bool force = false}) {
    if (!_started) return;
    if (force) _registered = null;
    _queue = _queue.then((_) => _registerNow()).catchError((
      Object e,
      StackTrace s,
    ) {
      // Tried again on the next start, sign-in or setting change.
      SafeLogger.error('push_register', e, s);
    });
  }

  Future<void> _registerNow() async {
    if (!ref.mounted) return;
    final uid = _signedInUser;
    if (uid == null) return;
    final token = await _messaging.getToken();
    // No token right now (offline, no Play services): keep what the server
    // has rather than clearing it.
    if (token == null || !ref.mounted) return;
    final prefs = ref.read(settingsControllerProvider);
    final key = [
      uid,
      token,
      prefs.languageCode,
      prefs.hideAmountsInNotifications,
      prefs.groupFamilyUpdates,
    ].join('|');
    if (key == _registered) return;
    await _gateway.register(
      deviceId: await _deviceId(),
      token: token,
      language: prefs.languageCode,
      hideAmounts: prefs.hideAmountsInNotifications,
      enabled: prefs.groupFamilyUpdates,
      appVersion: ref.read(appVersionProvider),
    );
    _registered = key;
  }

  /// Before signing out (still signed in): the server forgets this phone.
  Future<void> beforeSignOut() async {
    if (!state.available) return;
    try {
      await _gateway.unregister(await _deviceId());
    } catch (e, s) {
      // The token is also deleted below; FCM then refuses it.
      SafeLogger.error('push_unregister', e, s);
    }
  }

  /// After sign-out or account deletion: the token itself is invalidated,
  /// so even a server that missed the sign-out cannot reach this phone.
  Future<void> afterSignOut() async {
    _registered = null;
    await _deleteToken();
  }

  Future<void> _deleteToken() async {
    if (!state.available) return;
    try {
      await _messaging.deleteToken();
    } catch (e, s) {
      SafeLogger.error('push_delete_token', e, s);
    }
  }

  // -------------------------------------------------------------- messages

  Future<void> _ensureChannel() async {
    final l = lookupAppLocalizations(
      Locale(ref.read(settingsControllerProvider).languageCode),
    );
    await ref
        .read(notificationServiceProvider)
        .ensureUpdatesChannel(
          name: l.settingsGroupFamilyUpdates,
          description: l.settingsGroupFamilyUpdatesDesc,
        );
  }

  /// Arrived while the app is open: sync, and show it like Android does
  /// when the app is closed.
  Future<void> _received(PushMessage msg) async {
    unawaited(ref.read(syncControllerProvider.notifier).syncNow(silent: true));
    final route = msg.route;
    if (_signedInUser == null ||
        !ref.read(settingsControllerProvider).groupFamilyUpdates ||
        routeForPayload(route) == null) {
      return;
    }
    await ref
        .read(notificationServiceProvider)
        .showUpdate(
          title: msg.title ?? 'HisabMitra',
          body: msg.body ?? '',
          route: route!,
        );
  }

  /// A message arrived while the app was in the background (see
  /// [pushBackgroundHandler]): sync now, so the change is there on opening.
  void _listenForWake() {
    final port = ReceivePort();
    IsolateNameServer.removePortNameMapping(pushWakePortName);
    IsolateNameServer.registerPortWithName(port.sendPort, pushWakePortName);
    port.listen((_) {
      if (ref.mounted) {
        unawaited(
          ref.read(syncControllerProvider.notifier).syncNow(silent: true),
        );
      }
    });
    _wake = port;
  }

  /// A tapped update (`group:<id>` / `family:<id>`): opens it for a
  /// signed-in member. Signed out, removed, or not on this phone even after
  /// a sync: the app opens as it is and shows none of its data.
  Future<void> openPayload(String? payload) async {
    final route = routeForPayload(payload);
    if (route == null || _signedInUser == null) return;
    final i = payload!.indexOf(':');
    final scope = payload.substring(0, i);
    final id = payload.substring(i + 1);
    // Asked of the server when online: a removed person may still have
    // the old copy on the phone.
    final member = await _gateway.isMember(scope: scope, id: id);
    if (!ref.mounted || member == false) return;
    if (!await _onPhone(scope, id).first) {
      // Offline and unknown here: nothing to show.
      if (member == null) return;
      unawaited(
        ref.read(syncControllerProvider.notifier).syncNow(silent: true),
      );
      try {
        await _onPhone(
          scope,
          id,
        ).firstWhere((found) => found).timeout(const Duration(seconds: 15));
      } on TimeoutException {
        return;
      }
      if (!ref.mounted) return;
    }
    ref.read(notificationRouteProvider.notifier).open(route);
  }

  Stream<bool> _onPhone(String scope, String id) {
    final db = ref.read(appDatabaseProvider);
    if (scope == 'family') {
      return (db.select(db.familyHisabsCache)
            ..where((f) => f.id.equals(id) & f.deletedAt.isNull()))
          .watchSingleOrNull()
          .map((row) => row != null);
    }
    return (db.select(db.groupsCache)
          ..where((g) => g.id.equals(id) & g.deletedAt.isNull()))
        .watchSingleOrNull()
        .map((row) => row != null);
  }

  // ------------------------------------------------------------ permission

  /// A group or Family hisab was created or joined: explain and ask for
  /// notification permission, once.
  Future<void> groupOrFamilyStarted() => _maybeAsk();

  /// Once for people who already had a group or Family hisab before this
  /// version, never on a fresh first launch (onboarding finished in an
  /// earlier run of the app).
  Future<void> checkExistingUser() async {
    final startup = ref.read(initialPreferencesProvider);
    if (!state.available ||
        !startup.onboardingComplete ||
        !startup.accountVerified) {
      return;
    }
    if (await _hasGroupOrFamily()) await _maybeAsk();
  }

  Future<bool> _hasGroupOrFamily() async {
    final db = ref.read(appDatabaseProvider);
    final group =
        await (db.select(db.groupsCache)
              ..where((g) => g.isShared.equals(true) & g.deletedAt.isNull())
              ..limit(1))
            .getSingleOrNull();
    if (group != null) return true;
    final family =
        await (db.select(db.familyHisabsCache)
              ..where((f) => f.deletedAt.isNull())
              ..limit(1))
            .getSingleOrNull();
    return family != null;
  }

  Future<void> _maybeAsk() async {
    if (!state.available ||
        _signedInUser == null ||
        ref.read(settingsControllerProvider).pushPermissionAsked) {
      return;
    }
    final allowed = await ref
        .read(notificationServiceProvider)
        .notificationsEnabled();
    if (!ref.mounted) return;
    if (allowed == true) {
      // Already allowed (for reminders, or before Android 13).
      await _markAsked();
      return;
    }
    state = state.copyWith(promptRequested: true);
  }

  /// The explanation was answered; [allow] is "Continue" (then Android's
  /// own dialog). Either way it is not asked again.
  Future<void> answerPrompt({required bool allow}) async {
    state = state.copyWith(promptRequested: false);
    await _markAsked();
    if (allow) await ref.read(notificationServiceProvider).requestPermission();
  }

  Future<void> _markAsked() => ref
      .read(settingsControllerProvider.notifier)
      .update((p) => p.copyWith(pushPermissionAsked: true));

  void _stop() {
    for (final s in _subs) {
      unawaited(s.cancel());
    }
    _subs.clear();
    final wake = _wake;
    if (wake != null) {
      IsolateNameServer.removePortNameMapping(pushWakePortName);
      wake.close();
    }
    _notifications?.onPushTap = null;
  }
}

final pushControllerProvider = NotifierProvider<PushController, PushState>(
  PushController.new,
);
