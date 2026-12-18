/// Admin roles stored in `public.admins.role`.
///
/// Keep the wire values in sync with the `admins_role_check` constraint in
/// supabase/migrations. Scoped editors are admins too — they see the content
/// part of the dashboard, but every other admin RPC stays full-admin only.
enum AdminRole {
  admin('admin', 'أدمن'),
  contentEditor('content_editor', 'محرر محتوى'),
  contentQuizEditor('content_quiz_editor', 'محرر محتوى واختبارات');

  const AdminRole(this.wire, this.label);

  final String wire;
  final String label;

  static AdminRole? fromWire(Object? value) {
    if (value is! String) return null;
    for (final role in AdminRole.values) {
      if (role.wire == value) return role;
    }
    return null;
  }

  bool get isFullAdmin => this == AdminRole.admin;

  /// All three roles may edit curriculum content (lessons/units/questions).
  bool get canEditContent => true;

  /// Quiz delivery settings (quiz_size/quiz_ids) are restricted to full
  /// admins and the combined content + quiz editor.
  bool get canEditQuizzes => isFullAdmin || this == AdminRole.contentQuizEditor;
}
