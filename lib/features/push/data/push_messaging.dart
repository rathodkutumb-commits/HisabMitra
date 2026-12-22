import 'dart:async';
import 'dart:ui' show IsolateNameServer;

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/foundation.dart';

import '../../../core/security/safe_logger.dart';

/// A group / Family hisab update as the app sees it. The server wrote the
/// text in the user's language; [route] is `group:<id>` or `family:<id>`.
@immutable
class PushMessage {
  const PushMessage({this.title, this.body, this.route});

  factory PushMessage.fromRemote(RemoteMessage m) => PushMessage(
    title: m.notification?.title,
    body: m.notification?.body,
    route: m.data['route'] as String?,
  );

  final String? title;
  final String? body;
  final String? route;
}

/// Boundary to the push service (Firebase Cloud Messaging), so the rest of
/// the app and the tests never touch Firebase directly.
abstract interface class PushMessaging {
  /// False when the build has no Firebase configuration
  /// (no google-services.json): push is simply off then.
  bool get isAvailable;

  /// This phone's push token, or null when it cannot be had right now.
  Future<String?> getToken();
  Stream<String> get onTokenRefresh;

  /// Invalidates this phone's token (sign-out): messages to it fail.
  Future<void> deleteToken();

  /// Arrived while the app is on screen (Android shows nothing by itself).
  Stream<PushMessage> get onForegroundMessage;

  /// Tapped while the app was in the background.
  Stream<PushMessage> get onOpenedApp;

  /// The tap that started the app, if any.
  Future<PushMessage?> initialMessage();
}

/// Push is off (no Firebase configuration, tests, other platforms).
class UnavailablePushMessaging implements PushMessaging {
  const UnavailablePushMessaging();

  @override
  bool get isAvailable => false;
  @override
  Future<String?> getToken() async => null;
  @override
  Stream<String> get onTokenRefresh => const Stream.empty();
  @override
  Future<void> deleteToken() async {}
  @override
  Stream<PushMessage> get onForegroundMessage => const Stream.empty();
  @override
  Stream<PushMessage> get onOpenedApp => const Stream.empty();
  @override
  Future<PushMessage?> initialMessage() async => null;
}

/// Name under which the running app listens for "a message arrived in the
/// background" (see [pushBackgroundHandler]).
const pushWakePortName = 'hisabmitra.push.wake';

/// Runs in a background isolate when a message arrives while the app is not
/// on screen. Android shows the notification itself; this only tells a
/// still-running app to sync. When the app is closed nobody listens, and
/// the sync happens when it is opened.
@pragma('vm:entry-point')
Future<void> pushBackgroundHandler(RemoteMessage message) async {
  IsolateNameServer.lookupPortByName(pushWakePortName)?.send(null);
}

/// Uses FCM registration tokens (what the server's FCM HTTP v1 `token`
/// target takes). firebase_messaging 17 marks the token calls deprecated in
/// favour of registration by Firebase Installation ID, which needs a
/// manifest opt-in that turns the token calls off; they still work and are
/// kept until the server moves to FIDs.
// ignore_for_file: deprecated_member_use
class FirebasePushMessaging implements PushMessaging {
  const FirebasePushMessaging();

  static var _initialized = false;

  /// Starts Firebase once (from `main`). Without google-services.json in
  /// the build this fails quietly and push stays off.
  static Future<bool> initialize() async {
    if (_initialized) return true;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
      return false;
    }
    try {
      await Firebase.initializeApp();
      FirebaseMessaging.onBackgroundMessage(pushBackgroundHandler);
      _initialized = true;
    } catch (e, s) {
      SafeLogger.error('push_unavailable', e, s);
    }
    return _initialized;
  }

  static bool get isInitialized => _initialized;

  FirebaseMessaging get _m => FirebaseMessaging.instance;

  @override
  bool get isAvailable => _initialized;

  @override
  Future<String?> getToken() async {
    try {
      return await _m.getToken().timeout(const Duration(seconds: 20));
    } catch (e, s) {
      // No Google Play services, offline, …: tried again later.
      SafeLogger.error('push_token', e, s);
      return null;
    }
  }

  @override
  Stream<String> get onTokenRefresh => _m.onTokenRefresh;

  @override
  Future<void> deleteToken() => _m.deleteToken();

  @override
  Stream<PushMessage> get onForegroundMessage =>
      FirebaseMessaging.onMessage.map(PushMessage.fromRemote);

  @override
  Stream<PushMessage> get onOpenedApp =>
      FirebaseMessaging.onMessageOpenedApp.map(PushMessage.fromRemote);

  @override
  Future<PushMessage?> initialMessage() async {
    final m = await _m.getInitialMessage();
    return m == null ? null : PushMessage.fromRemote(m);
  }
}
