import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/admin_role.dart';
import '../models/admin_stats.dart';

/// Client for the admin RPCs, scoped content editing and the admin-push edge
/// function. Every RPC is a security-definer function gated server-side:
/// full admins (fn_is_admin()) reach all of them, scoped editors only reach
/// content RPCs (fn_can_edit_content()) and quiz settings (fn_can_edit_quizzes()).
/// Being logged in without the required role yields `not authorized`.
class AdminRepository {
  final SupabaseClient _client;

  AdminRepository(this._client);

  /// Whether the signed-in user is in the dedicated admins table, via the
  /// fn_is_admin() RPC. Used by SessionProvider to show/hide the dashboard
  /// button — display only; the server re-checks on every admin call.
  Future<bool> fetchIsAdmin() async {
    if (_client.auth.currentUser?.id == null) return false;
    final result = await _client.rpc('fn_is_admin');
    return result == true;
  }

  /// The signed-in user's role from public.admins (null for ordinary users).
  /// Drives which dashboard tabs are shown — display only; the server still
  /// re-checks the role on every admin RPC and RLS write.
  Future<AdminRole?> fetchAdminRole() async {
    if (_client.auth.currentUser?.id == null) return null;
    final result = await _client.rpc('fn_my_admin_role');
    return AdminRole.fromWire(result);
  }

  /// Full-admin only: grant a scoped role to an existing user.
  Future<void> grantRole(String userId, AdminRole role) async {
    await _client.rpc(
      'admin_grant_admin',
      params: {'p_user_id': userId, 'p_role': role.wire},
    );
  }

  /// Full-admin only: remove a user's admin membership entirely.
  Future<void> revokeAdmin(String userId) async {
    await _client.rpc('admin_revoke_admin', params: {'p_user_id': userId});
  }

  Future<AdminOverview> fetchOverview() async {
    final result = await _client.rpc('admin_overview');
    return AdminOverview.fromJson(result as Map<String, dynamic>);
  }

  Future<AdminUsersPage> fetchUsers({
    String search = '',
    String? segment,
    int limit = 50,
    int offset = 0,
  }) async {
    final result = await _client.rpc(
      'admin_users',
      params: {
        'p_search': search,
        'p_segment': ?segment,
        'p_limit': limit,
        'p_offset': offset,
      },
    );
    return AdminUsersPage.fromJson(result as Map<String, dynamic>);
  }

  Future<AdminUserDetail> fetchUserDetail(String userId) async {
    final result = await _client.rpc(
      'admin_user_detail',
      params: {'p_user_id': userId},
    );
    return AdminUserDetail.fromJson(result as Map<String, dynamic>);
  }

  Future<List<AdminSubjectStat>> fetchContentStats() async {
    final result = await _client.rpc('admin_content_stats');
    return [
      for (final row in (result as List<dynamic>))
        AdminSubjectStat.fromJson(row as Map<String, dynamic>),
    ];
  }

  Future<List<AdminDayStat>> fetchActivity({int days = 30}) async {
    final result = await _client.rpc(
      'admin_activity',
      params: {'p_days': days},
    );
    return [
      for (final row in (result as List<dynamic>))
        AdminDayStat.fromJson(row as Map<String, dynamic>),
    ];
  }

  /// Per-question accuracy, ranked hardest-first (admin_question_stats).
  Future<AdminQuestionStatsPayload> fetchQuestionStats({
    int minAttempts = 3,
    int limit = 200,
  }) async {
    final result = await _client.rpc(
      'admin_question_stats',
      params: {'p_min_attempts': minAttempts, 'p_limit': limit},
    );
    return AdminQuestionStatsPayload.fromJson(result as Map<String, dynamic>);
  }

  /// Push token coverage + send history (admin_push_health RPC).
  Future<AdminPushHealth> fetchPushHealth() async {
    final result = await _client.rpc('admin_push_health');
    return AdminPushHealth.fromJson(result as Map<String, dynamic>);
  }

  /// Server-side targeted reset (admin_reset_user RPC).
  Future<void> resetUser({
    required String userId,
    required AdminResetTarget target,
  }) async {
    await _client.rpc(
      'admin_reset_user',
      params: {'p_user_id': userId, 'p_target': target.name},
    );
  }

  /// Grants hearts/gems/XP via the admin_grant_user RPC (audited with
  /// reason/source 'admin_grant'). Hearts respect the 0..7 cap — check
  /// [AdminGrantResult.applied] vs the requested amount.
  Future<AdminGrantResult> grantToUser({
    required String userId,
    required AdminGrantTarget target,
    required int amount,
  }) async {
    final result = await _client.rpc(
      'admin_grant_user',
      params: {
        'p_user_id': userId,
        'p_target': target.name,
        'p_amount': amount,
      },
    );
    return AdminGrantResult.fromJson(result as Map<String, dynamic>);
  }

  /// Fingerprint-grouped client errors (admin_client_errors RPC).
  Future<AdminClientErrorsPayload> fetchClientErrors({int limit = 50}) async {
    final result = await _client.rpc(
      'admin_client_errors',
      params: {'p_limit': limit},
    );
    return AdminClientErrorsPayload.fromJson(result as Map<String, dynamic>);
  }

  /// D1/D7/D30 cohort retention (admin_retention RPC, 7..90 days).
  Future<AdminRetentionPayload> fetchRetention({int days = 30}) async {
    final result = await _client.rpc(
      'admin_retention',
      params: {'p_days': days},
    );
    return AdminRetentionPayload.fromJson(result as Map<String, dynamic>);
  }

  /// Sends a push via the admin-push edge function (verify_jwt + server-side
  /// is_admin check). Omit [userId] to broadcast to all devices, or pass
  /// [segment] ('dormant_7d' / 'active_7d') to target an audience; [userId]
  /// wins over [segment].
  Future<AdminPushResult> sendNotification({
    required String body,
    String? userId,
    String? segment,
  }) async {
    final payload = <String, dynamic>{'body': body};
    if (userId != null) {
      payload['user_id'] = userId;
    }
    if (segment != null) {
      payload['segment'] = segment;
    }
    final response = await _client.functions.invoke(
      'admin-push',
      body: payload,
    );
    return AdminPushResult.fromJson(response.data as Map<String, dynamic>);
  }
}
