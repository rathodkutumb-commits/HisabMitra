import 'dart:async';

import 'package:hisabmitra/core/database/app_database.dart';
import 'package:hisabmitra/features/push/data/push_device_gateway.dart';
import 'package:hisabmitra/features/push/data/push_messaging.dart';
import 'package:hisabmitra/features/reminders/application/notification_service.dart';
import 'package:hisabmitra/features/synchronization/application/sync_controller.dart';
import 'package:hisabmitra/features/synchronization/data/sync_service.dart';

/// Firebase Cloud Messaging stand-in: a settable token and message streams.
class FakePushMessaging implements PushMessaging {
  String? token = 'token-1';
  var deletedTokens = 0;
  PushMessage? launchedBy;
  final refresh = StreamController<String>.broadcast();
  final foreground = StreamController<PushMessage>.broadcast();
  final opened = StreamController<PushMessage>.broadcast();

  @override
  bool get isAvailable => true;
  @override
  Future<String?> getToken() async => token;
  @override
  Stream<String> get onTokenRefresh => refresh.stream;
  @override
  Future<void> deleteToken() async {
    deletedTokens++;
    token = null;
  }

  @override
  Stream<PushMessage> get onForegroundMessage => foreground.stream;
  @override
  Stream<PushMessage> get onOpenedApp => opened.stream;
  @override
  Future<PushMessage?> initialMessage() async {
    final m = launchedBy;
    launchedBy = null;
    return m;
  }
}

/// One `register_push_device` call as the server received it.
typedef Registration = ({
  String deviceId,
  String? token,
  String language,
  bool hideAmounts,
  bool enabled,
});

class FakePushDeviceGateway implements PushDeviceGateway {
  final registrations = <Registration>[];
  final unregistered = <String>[];

  /// Answers to "still a member?" by `scope:id`; missing means offline.
  final members = <String, bool>{};

  Registration get last => registrations.last;

  @override
  Future<void> register({
    required String deviceId,
    required String? token,
    required String language,
    required bool hideAmounts,
    required bool enabled,
    required String appVersion,
  }) async => registrations.add((
    deviceId: deviceId,
    token: token,
    language: language,
    hideAmounts: hideAmounts,
    enabled: enabled,
  ));

  @override
  Future<void> unregister(String deviceId) async => unregistered.add(deviceId);

  @override
  Future<bool?> isMember({required String scope, required String id}) async =>
      members['$scope:$id'];
}

/// The phone's notifications, recorded instead of shown.
class RecordingNotifications extends NotificationService {
  RecordingNotifications(super.ref);

  final shown = <({String title, String body, String route})>[];
  final channels = <String>[];
  var permissionRequests = 0;
  bool? enabled = false;

  @override
  Future<bool> initialize() async => false;
  @override
  Future<bool> requestPermission() async {
    permissionRequests++;
    return true;
  }

  @override
  Future<bool?> notificationsEnabled() async => enabled;
  @override
  Future<void> ensureUpdatesChannel({
    required String name,
    required String description,
  }) async => channels.add(name);
  @override
  Future<void> showUpdate({
    required String title,
    required String body,
    required String route,
  }) async => shown.add((title: title, body: body, route: route));
  @override
  Future<void> schedule(ReminderRow r) async {}
  @override
  Future<void> cancel(int notificationId) async {}
}

class CountingSync extends SyncController {
  var calls = 0;

  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<SyncReport?> syncNow({bool silent = false}) async {
    calls++;
    return null;
  }
}
