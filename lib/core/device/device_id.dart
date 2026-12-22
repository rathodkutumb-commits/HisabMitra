import '../database/app_database.dart';
import '../providers.dart';

/// This install's id (`user_devices.id` on the server). Created once and
/// kept across sign-outs: the phone stays the same phone, whichever account
/// signs in on it.
Future<String> readDeviceId(
  AppDatabase db,
  IdGenerator ids,
  Clock clock,
) async {
  const key = 'device.id';
  final existing = await (db.select(
    db.appSettings,
  )..where((s) => s.key.equals(key))).getSingleOrNull();
  if (existing != null) return existing.value;
  final id = ids.newId();
  await db
      .into(db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: key,
          value: id,
          updatedAt: clock.now(),
        ),
      );
  return id;
}
