import 'package:flutter_test/flutter_test.dart';
import 'package:haffar/models/admin_role.dart';

void main() {
  group('AdminRole', () {
    test('maps every wire value and rejects unknown ones', () {
      expect(AdminRole.fromWire('admin'), AdminRole.admin);
      expect(AdminRole.fromWire('content_editor'), AdminRole.contentEditor);
      expect(
        AdminRole.fromWire('content_quiz_editor'),
        AdminRole.contentQuizEditor,
      );
      expect(AdminRole.fromWire(null), isNull);
      expect(AdminRole.fromWire('viewer'), isNull);
      expect(AdminRole.fromWire(42), isNull);
    });

    test('all roles edit content, only quiz role edits quiz delivery', () {
      for (final role in AdminRole.values) {
        expect(role.canEditContent, isTrue);
      }
      expect(AdminRole.admin.canEditQuizzes, isTrue);
      expect(AdminRole.contentQuizEditor.canEditQuizzes, isTrue);
      expect(AdminRole.contentEditor.canEditQuizzes, isFalse);
    });

    test('only the admin role is a full admin', () {
      expect(AdminRole.admin.isFullAdmin, isTrue);
      expect(AdminRole.contentEditor.isFullAdmin, isFalse);
      expect(AdminRole.contentQuizEditor.isFullAdmin, isFalse);
    });

    test('wire values match the admins table constraint', () {
      expect(AdminRole.values.map((role) => role.wire).toSet(), {
        'admin',
        'content_editor',
        'content_quiz_editor',
      });
    });
  });
}
