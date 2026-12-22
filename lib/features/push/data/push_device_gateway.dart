import 'package:supabase_flutter/supabase_flutter.dart';

/// Server side of push: this phone's token and preferences, and whether
/// the user still belongs to a group / Family hisab. Who receives a
/// notification is decided on the server, never here.
abstract interface class PushDeviceGateway {
  /// Stores this phone's [token] (null clears it), the language of the
  /// texts, "hide amounts" and the "Group & family updates" switch for the
  /// signed-in account. A token another account held moves here.
  Future<void> register({
    required String deviceId,
    required String? token,
    required String language,
    required bool hideAmounts,
    required bool enabled,
    required String appVersion,
  });

  /// Sign-out: this phone gets nothing more for the account.
  Future<void> unregister(String deviceId);

  /// Whether the user is still an active member of the group (`scope`
  /// `group`) or Family hisab (`family`); null when it cannot be checked.
  Future<bool?> isMember({required String scope, required String id});
}

class SupabasePushDeviceGateway implements PushDeviceGateway {
  SupabasePushDeviceGateway(this._client);

  final SupabaseClient _client;
  static const _timeout = Duration(seconds: 15);

  @override
  Future<void> register({
    required String deviceId,
    required String? token,
    required String language,
    required bool hideAmounts,
    required bool enabled,
    required String appVersion,
  }) => _client
      .rpc<Object?>(
        'register_push_device',
        params: {
          'p_device_id': deviceId,
          'p_token': token,
          'p_language': language,
          'p_hide_amounts': hideAmounts,
          'p_enabled': enabled,
          'p_app_version': appVersion,
        },
      )
      .timeout(_timeout);

  @override
  Future<void> unregister(String deviceId) => _client
      .rpc<Object?>('unregister_push_device', params: {'p_device_id': deviceId})
      .timeout(_timeout);

  @override
  Future<bool?> isMember({required String scope, required String id}) async {
    try {
      final res = await _client
          .rpc<Object?>(
            scope == 'family' ? 'is_family_member' : 'is_group_member',
            params: {scope == 'family' ? 'p_family_id' : 'p_group_id': id},
          )
          .timeout(const Duration(seconds: 5));
      return res is bool ? res : null;
    } catch (_) {
      return null;
    }
  }
}

/// No cloud configuration: there is nothing to register with.
class NotConfiguredPushDeviceGateway implements PushDeviceGateway {
  const NotConfiguredPushDeviceGateway();

  @override
  Future<void> register({
    required String deviceId,
    required String? token,
    required String language,
    required bool hideAmounts,
    required bool enabled,
    required String appVersion,
  }) async {}

  @override
  Future<void> unregister(String deviceId) async {}

  @override
  Future<bool?> isMember({required String scope, required String id}) async =>
      null;
}
