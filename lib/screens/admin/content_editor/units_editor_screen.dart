import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import 'package:provider/provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../design_system/colors.dart';
import '../../../models/lesson.dart';
import '../../../models/question.dart';
import '../../../models/unit.dart';
import '../../../providers/content_provider.dart';
import '../../../providers/session_provider.dart';
import '../../../services/content_admin_repository.dart';
import '../../../services/content_repository.dart';
import '../../../utils/content_validators.dart';
import '../../../utils/routes.dart';
import '../admin_widgets.dart';
import 'editor_dialogs.dart';
import 'lesson_template_sheet.dart';
import 'quiz_delivery_card.dart';

/// Units + lessons management for one subject: create/delete units, add,
/// remove, and reorder lessons inside a unit, and edit lesson titles.
/// Route: /admin/content/editor/units
///
/// Lessons are dynamic: a unit holds any number of them, `lesson_index` is a
/// stable identity (progress keys), and `position` is the only thing that
/// changes when lessons move. Structure rules live in SECURITY DEFINER RPCs.
class ContentUnitsScreen extends StatefulWidget {
  final String subjectId;

  const ContentUnitsScreen({super.key, required this.subjectId});

  @override
  State<ContentUnitsScreen> createState() => _ContentUnitsScreenState();
}

class _ContentUnitsScreenState extends State<ContentUnitsScreen> {
  late final ContentRepository _repo;
  late final ContentAdminRepository _admin;
  String _subjectName = '';
  List<Unit> _units = const [];

  /// Lessons of this subject grouped by unit_index, ordered by position.
  Map<int, List<Lesson>> _lessonsByUnit = {};
  bool _loading = true;
  bool _saving = false;
  Object? _error;

  @override
  void initState() {
    super.initState();
    final client = Supabase.instance.client;
    _repo = ContentRepository(client);
    _admin = ContentAdminRepository(client);
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final subjects = await _repo.fetchSubjects();
      final lessons = await _repo.fetchLessons();
      final subject = subjects.where((s) => s.id == widget.subjectId).toList();
      if (subject.isEmpty) throw StateError('المادة غير موجودة');
      final resolved = subject.first;
      final units = List<Unit>.of(resolved.units);
      final byUnit = <int, List<Lesson>>{};
      for (final lesson in lessons) {
        if (lesson.subjectId != widget.subjectId) continue;
        byUnit.putIfAbsent(lesson.unitIndex, () => []).add(lesson);
      }
      for (final list in byUnit.values) {
        list.sort((a, b) => a.position.compareTo(b.position));
      }
      if (!mounted) return;
      setState(() {
        _subjectName = resolved.name;
        _units = units;
        _lessonsByUnit = byUnit;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e;
        _loading = false;
      });
    }
  }

  List<Lesson> _lessonsOf(Unit unit) => _lessonsByUnit[unit.index] ?? const [];

  Future<void> _refreshStudentContent() async {
    if (!mounted) return;
    try {
      await context.read<ContentProvider>().loadContent();
    } catch (_) {
      // Best-effort student cache refresh.
    }
  }

  Future<void> _addUnit() async {
    final title = await showTextPromptDialog(
      context,
      title: 'إضافة وحدة',
      label: 'عنوان الوحدة',
      max: 120,
    );
    if (title == null || !mounted) return;
    try {
      await _admin.createUnit(widget.subjectId, title);
      await _load();
      if (!mounted) return;
      editorSnack(
        context,
        success:
            'تمت إضافة الوحدة مع 3 دروس كمسودات — أكمل محتواها ثم اضغط حفظ',
      );
    } catch (e) {
      if (!mounted) return;
      editorSnack(context, error: e);
    }
  }

  Future<void> _renameUnit(Unit unit) async {
    final title = await showTextPromptDialog(
      context,
      title: 'تعديل عنوان الوحدة',
      label: 'العنوان',
      initial: unit.title,
      max: 120,
    );
    if (title == null || title == unit.title || !mounted) return;
    try {
      await _admin.renameUnit(unit.id, title);
      await _load();
      await _refreshStudentContent();
      if (!mounted) return;
      editorSnack(context, success: 'تم حفظ العنوان');
    } catch (e) {
      if (!mounted) return;
      editorSnack(context, error: e);
    }
  }

  /// Edits the unit exercise's XP economy (base reward + wrong deduction)
  /// through a validated dialog. The preview mixes in the Σ per-question
  /// rewards of the unit's question pool.
  Future<void> _editUnitXp(Unit unit) async {
    if (!mounted) return;
    final xpBaseController = TextEditingController(
      text: unit.xpBase.toString(),
    );
    final penaltyController = TextEditingController(
      text: unit.wrongPenalty.toString(),
    );
    final lessonIndexes = _lessonsOf(unit).map((l) => l.index).toSet();
    final rewardSum = context
        .read<ContentProvider>()
        .questionsOf(widget.subjectId)
        .where((q) => lessonIndexes.contains(q.lessonIndex))
        .fold(0, (sum, q) => sum + q.xpReward);
    final result = await showDialog<(int, int)>(
      context: context,
      builder: (dialogContext) => _UnitXpDialog(
        unit: unit,
        rewardSum: rewardSum,
        xpBaseController: xpBaseController,
        penaltyController: penaltyController,
      ),
    );
    xpBaseController.dispose();
    penaltyController.dispose();
    if (result == null || !mounted) return;
    try {
      await _admin.updateUnitEconomy(
        unitId: unit.id,
        xpBase: result.$1,
        wrongPenalty: result.$2,
      );
      await _load();
      await _refreshStudentContent();
      if (!mounted) return;
      editorSnack(context, success: 'تم حفظ نقاط الوحدة');
    } catch (e) {
      if (!mounted) return;
      editorSnack(context, error: e);
    }
  }

  /// Edits the unit exercise delivery (عدد الأسئلة / الأسئلة المحددة) via
  /// the shared two-mode dialog, then saves through [updateUnitQuiz].
  /// Pinned-mode pool = the questions of the unit's lessons.
  Future<void> _editUnitQuiz(Unit unit) async {
    // Quiz delivery is full-admin / content+quiz-editor only. Guard at entry
    // so a stale UI or a deep link can't open the dialog or call the RPC.
    if (!mounted ||
        context.read<SessionProvider>().adminRole?.canEditQuizzes != true) {
      return;
    }
    final sizeController = TextEditingController(
      text: unit.quizSize?.toString() ?? '',
    );
    final lessonIndexes = _lessonsOf(unit).map((l) => l.index).toSet();
    final unitQuestions = context
        .read<ContentProvider>()
        .questionsOf(widget.subjectId)
        .where((q) => lessonIndexes.contains(q.lessonIndex))
        .toList();
    final result = await showDialog<(int?, List<String>)>(
      context: context,
      builder: (dialogContext) => _UnitQuizDialog(
        unit: unit,
        questions: unitQuestions,
        initialMode: unit.quizIds.isNotEmpty
            ? QuizDeliveryMode.pinned
            : QuizDeliveryMode.fixedCount,
        sizeController: sizeController,
        initialSelected: List.of(unit.quizIds),
      ),
    );
    sizeController.dispose();
    if (result == null || !mounted) return;
    try {
      await _admin.updateUnitQuiz(
        unitId: unit.id,
        quizSize: result.$1,
        quizIds: result.$2,
      );
      await _load();
      await _refreshStudentContent();
      if (!mounted) return;
      editorSnack(context, success: 'تم حفظ إعدادات التمرين');
    } catch (e) {
      if (!mounted) return;
      editorSnack(context, error: e);
    }
  }

  Future<void> _deleteUnit(Unit unit) async {
    final lessonCount = _lessonsOf(unit).length;
    final ok = await showConfirmDialog(
      context,
      title: 'حذف الوحدة',
      message:
          'سيتم حذف الوحدة "${unit.title}" و${Unit.lessonsCountLabel(lessonCount)} '
          'وجميع أسئلتها وتمريناتها وتقدم الطلاب فيها نهائياً. '
          'هذا لا يمكن التراجع عنه.',
    );
    if (!ok || !mounted) return;
    try {
      await _admin.deleteUnit(widget.subjectId, unit.index);
      await _load();
      await _refreshStudentContent();
      if (!mounted) return;
      editorSnack(context, success: 'تم حذف الوحدة');
    } catch (e) {
      if (!mounted) return;
      editorSnack(context, error: e);
    }
  }

  /// Adds a draft lesson to [unit]: the template picker runs first (cancel
  /// creates nothing), then the lesson shell is created and non-blank
  /// templates seed its `summary`.
  Future<void> _addLesson(Unit unit) async {
    final template = await showLessonTemplateSheet(context);
    if (template == null || !mounted) return;
    try {
      final created = await _admin.createLesson(widget.subjectId, unit.index);
      if (!template.isBlank) {
        await _admin.updateLesson(
          lessonId: created['id'] as String,
          summary: template.markdown,
        );
      }
      await _load();
      if (!mounted) return;
      editorSnack(
        context,
        success: template.isBlank
            ? 'تمت إضافة الدرس كمسودة — لن يظهر للطلاب قبل الحفظ'
            : 'تمت إضافة الدرس بالقالب "${template.title}" كمسودة',
      );
    } catch (e) {
      if (!mounted) return;
      editorSnack(context, error: e);
    }
  }

  /// Publishes all draft lessons of this subject after validating required
  /// content client-side; the server re-validates and rejects atomically
  /// (`lessons incomplete: ...`) if anything is still missing.
  Future<void> _publish() async {
    final incomplete = <String>[
      for (final list in _lessonsByUnit.values)
        for (final lesson in list)
          if (!lesson.published &&
              (lesson.title.trim().isEmpty || lesson.summary.trim().isEmpty))
            (lesson.title.trim().isEmpty ? '(بلا عنوان)' : lesson.title.trim()),
    ];
    if (incomplete.isNotEmpty) {
      editorSnack(
        context,
        errorMessage: 'أكمل محتوى هذه الدروس أولاً: ${incomplete.join(' | ')}',
      );
      return;
    }
    setState(() => _saving = true);
    try {
      final count = await _admin.publishLessons(widget.subjectId);
      await _load();
      await _refreshStudentContent();
      if (!mounted) return;
      editorSnack(
        context,
        success: count > 0
            ? 'تم حفظ الدروس وظهرت للطلاب ($count)'
            : 'لا توجد دروس جديدة للنشر',
      );
    } catch (e) {
      if (!mounted) return;
      editorSnack(context, error: e);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _deleteLesson(Lesson lesson) async {
    final ok = await showConfirmDialog(
      context,
      title: 'حذف الدرس',
      message:
          'سيتم حذف الدرس "${lesson.title}" مع جميع أسئلته وتقدم الطلاب فيه '
          'نهائياً. هذا لا يمكن التراجع عنه.',
    );
    if (!ok || !mounted) return;
    try {
      await _admin.deleteLesson(widget.subjectId, lesson.index);
      await _load();
      await _refreshStudentContent();
      if (!mounted) return;
      editorSnack(context, success: 'تم حذف الدرس');
    } catch (e) {
      if (!mounted) return;
      editorSnack(context, error: e);
    }
  }

  Future<void> _renameLesson(Lesson lesson) async {
    final title = await showTextPromptDialog(
      context,
      title: 'تعديل عنوان الدرس',
      label: 'العنوان',
      initial: lesson.title,
      max: 120,
    );
    if (title == null || title == lesson.title || !mounted) return;
    try {
      await _admin.updateLesson(
        lessonId: lesson.id,
        title: title,
        summary: lesson.summary,
        keyPoints: lesson.keyPoints,
      );
      await _load();
      await _refreshStudentContent();
      if (!mounted) return;
      editorSnack(context, success: 'تم حفظ العنوان');
    } catch (e) {
      if (!mounted) return;
      editorSnack(context, error: e);
    }
  }

  Future<void> _moveLesson(Lesson lesson, int delta) async {
    try {
      await _admin.moveLesson(widget.subjectId, lesson.index, delta);
      await _load();
      await _refreshStudentContent();
      if (!mounted) return;
      editorSnack(context, success: 'تم تحريك الدرس');
    } catch (e) {
      if (!mounted) return;
      editorSnack(context, error: e);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_loading && _error == null && _units.isEmpty) {
      return Scaffold(appBar: _appBar(), body: const AdminLoadingView());
    }
    if (_error != null && _units.isEmpty) {
      return Scaffold(
        appBar: _appBar(),
        body: AdminErrorView(message: adminMessage(_error), onRetry: _load),
      );
    }
    return Scaffold(
      appBar: _appBar(),
      body: RefreshIndicator(
        onRefresh: _load,
        child: ListView.builder(
          padding: const EdgeInsets.all(16),
          itemCount: _units.length + 1,
          itemBuilder: (context, i) {
            if (i == 0) {
              return Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: OutlinedButton.icon(
                  onPressed: _addUnit,
                  icon: const Icon(Icons.add),
                  label: const Text(
                    'إضافة وحدة',
                    style: TextStyle(
                      fontFamily: kAdminFont,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              );
            }
            final unit = _units[i - 1];
            return Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: _UnitEditorCard(
                unit: unit,
                unitNumber: i,
                lessons: _lessonsOf(unit),
                onRenameUnit: () => _renameUnit(unit),
                onEditXp: () => _editUnitXp(unit),
                onEditQuiz: () => _editUnitQuiz(unit),
                onDeleteUnit: () => _deleteUnit(unit),
                onAddLesson: () => _addLesson(unit),
                onDeleteLesson: _deleteLesson,
                onRenameLesson: _renameLesson,
                onMoveLesson: _moveLesson,
                onOpenLesson: (lesson) => context.push(
                  '${Routes.adminContentLesson}'
                  '?id=${lesson.id}&subject=${widget.subjectId}',
                ),
                onOpenQuestions: (lesson, number) => context.push(
                  '${Routes.adminContentQuestions}'
                  '?subject=${widget.subjectId}'
                  '&index=${lesson.index}'
                  '&number=$number',
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  PreferredSizeWidget _appBar() => AppBar(
    title: Text(
      _subjectName.isEmpty ? 'الوحدات' : 'وحدات $_subjectName',
      style: const TextStyle(
        fontFamily: kAdminFont,
        fontSize: 17,
        fontWeight: FontWeight.w800,
        color: HaffarColors.textPrimary,
      ),
    ),
    actions: [
      Padding(
        padding: const EdgeInsetsDirectional.only(end: 12),
        child: TextButton(
          onPressed: _saving ? null : _publish,
          child: _saving
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Text(
                  'حفظ',
                  style: TextStyle(
                    fontFamily: kAdminFont,
                    fontWeight: FontWeight.w800,
                    color: HaffarColors.primaryDark,
                  ),
                ),
        ),
      ),
    ],
    backgroundColor: HaffarColors.white,
    surfaceTintColor: Colors.white,
    elevation: 0,
    scrolledUnderElevation: 0,
  );
}

class _UnitEditorCard extends StatelessWidget {
  final Unit unit;
  final int unitNumber;
  final List<Lesson> lessons;
  final Future<void> Function() onRenameUnit;
  final Future<void> Function() onEditXp;
  final Future<void> Function() onEditQuiz;
  final Future<void> Function() onDeleteUnit;
  final Future<void> Function() onAddLesson;
  final Future<void> Function(Lesson) onDeleteLesson;
  final Future<void> Function(Lesson) onRenameLesson;
  final Future<void> Function(Lesson, int) onMoveLesson;
  final void Function(Lesson) onOpenLesson;
  final void Function(Lesson, int) onOpenQuestions;

  const _UnitEditorCard({
    required this.unit,
    required this.unitNumber,
    required this.lessons,
    required this.onRenameUnit,
    required this.onEditXp,
    required this.onEditQuiz,
    required this.onDeleteUnit,
    required this.onAddLesson,
    required this.onDeleteLesson,
    required this.onRenameLesson,
    required this.onMoveLesson,
    required this.onOpenLesson,
    required this.onOpenQuestions,
  });

  @override
  Widget build(BuildContext context) {
    final canEditQuizzes =
        context.watch<SessionProvider>().adminRole?.canEditQuizzes == true;
    return AdminSectionCard(
      title: 'الوحدة $unitNumber — ${unit.title}',
      child: Column(
        children: [
          Wrap(
            alignment: WrapAlignment.end,
            children: [
              if (canEditQuizzes)
                TextButton.icon(
                  onPressed: onEditQuiz,
                  icon: const Icon(Icons.tune, size: 16),
                  label: const Text(
                    'أسئلة التمرين',
                    style: TextStyle(fontFamily: kAdminFont, fontSize: 12),
                  ),
                ),
              TextButton.icon(
                onPressed: onEditXp,
                icon: const Icon(Icons.stars_outlined, size: 16),
                label: const Text(
                  'نقاط الوحدة',
                  style: TextStyle(fontFamily: kAdminFont, fontSize: 12),
                ),
              ),
              TextButton.icon(
                onPressed: onRenameUnit,
                icon: const Icon(Icons.edit_outlined, size: 16),
                label: const Text(
                  'تعديل العنوان',
                  style: TextStyle(fontFamily: kAdminFont, fontSize: 12),
                ),
              ),
              TextButton.icon(
                onPressed: onDeleteUnit,
                icon: const Icon(Icons.delete_outline, size: 16),
                label: const Text(
                  'حذف الوحدة',
                  style: TextStyle(
                    fontFamily: kAdminFont,
                    fontSize: 12,
                    color: HaffarColors.error,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 2),
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Text(
              'نقاط تمرين الوحدة: أساس ${unit.xpBase} • '
              'خصم الخطأ ${unit.wrongPenalty} نقطة',
              textAlign: TextAlign.end,
              style: const TextStyle(
                fontFamily: kAdminFont,
                fontSize: 11,
                color: HaffarColors.grey3,
              ),
            ),
          ),
          const SizedBox(height: 4),
          for (var k = 0; k < lessons.length; k++) ...[
            _lessonRow(context, k),
            if (k < lessons.length - 1) const Divider(height: 10),
          ],
          if (lessons.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 8),
              child: Text(
                'لا توجد دروس في هذه الوحدة',
                style: TextStyle(
                  fontFamily: kAdminFont,
                  fontSize: 12,
                  color: HaffarColors.grey3,
                ),
              ),
            ),
          const Divider(height: 10),
          TextButton.icon(
            onPressed: onAddLesson,
            icon: const Icon(Icons.add, size: 16),
            label: const Text(
              'إضافة درس',
              style: TextStyle(fontFamily: kAdminFont, fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  Widget _lessonRow(BuildContext context, int localIndex) {
    final lesson = lessons[localIndex];
    final canDelete = lessons.length > 1;
    return InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () => onOpenLesson(lesson),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            Container(
              width: 26,
              height: 26,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: HaffarColors.primary.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Text(
                '${localIndex + 1}',
                style: const TextStyle(
                  fontFamily: kAdminFont,
                  fontSize: 11,
                  fontWeight: FontWeight.w800,
                  color: HaffarColors.primaryDark,
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                lesson.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontFamily: kAdminFont,
                  fontSize: 13,
                  color: HaffarColors.textPrimary,
                ),
              ),
            ),
            if (!lesson.published) ...[
              const SizedBox(width: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: kChartOrange.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: const Text(
                  'مسودة',
                  style: TextStyle(
                    fontFamily: kAdminFont,
                    fontSize: 9,
                    fontWeight: FontWeight.w800,
                    color: kChartOrange,
                  ),
                ),
              ),
            ],
            IconButton(
              tooltip: 'سؤال داخل الدرس',
              visualDensity: VisualDensity.compact,
              onPressed: () => onOpenQuestions(lesson, localIndex + 1),
              icon: const Icon(
                Icons.quiz_outlined,
                size: 18,
                color: HaffarColors.textSecondary,
              ),
            ),
            IconButton(
              tooltip: 'تعديل العنوان',
              visualDensity: VisualDensity.compact,
              onPressed: () => onRenameLesson(lesson),
              icon: const Icon(
                Icons.edit_outlined,
                size: 18,
                color: HaffarColors.textSecondary,
              ),
            ),
            IconButton(
              tooltip: canDelete ? 'حذف الدرس' : 'آخر درس في الوحدة',
              visualDensity: VisualDensity.compact,
              onPressed: canDelete ? () => onDeleteLesson(lesson) : null,
              icon: Icon(
                Icons.delete_outline,
                size: 18,
                color: canDelete ? HaffarColors.error : HaffarColors.grey3,
              ),
            ),
            IconButton(
              tooltip: 'تحريك لأعلى',
              visualDensity: VisualDensity.compact,
              onPressed: localIndex > 0 ? () => onMoveLesson(lesson, -1) : null,
              icon: const Icon(Icons.arrow_upward, size: 18),
            ),
            IconButton(
              tooltip: 'تحريك لأسفل',
              visualDensity: VisualDensity.compact,
              onPressed: localIndex < lessons.length - 1
                  ? () => onMoveLesson(lesson, 1)
                  : null,
              icon: const Icon(Icons.arrow_downward, size: 18),
            ),
          ],
        ),
      ),
    );
  }
}

/// XP settings dialog for one unit's exercise: base reward and wrong-answer
/// deduction with a live preview over the unit's per-question reward sum.
/// Pops `(xpBase, wrongPenalty)` on save, null on cancel / invalid input.
class _UnitXpDialog extends StatefulWidget {
  final Unit unit;
  final int rewardSum;
  final TextEditingController xpBaseController;
  final TextEditingController penaltyController;

  const _UnitXpDialog({
    required this.unit,
    required this.rewardSum,
    required this.xpBaseController,
    required this.penaltyController,
  });

  @override
  State<_UnitXpDialog> createState() => _UnitXpDialogState();
}

class _UnitXpDialogState extends State<_UnitXpDialog> {
  String? _error;

  (int, int)? parseValues() {
    final xpBase = int.tryParse(widget.xpBaseController.text.trim());
    final penalty = int.tryParse(widget.penaltyController.text.trim());
    if (xpBase == null || penalty == null) return null;
    if (validateXpBase(xpBase) != null ||
        validateWrongPenalty(penalty) != null) {
      return null;
    }
    return (xpBase, penalty);
  }

  @override
  Widget build(BuildContext context) {
    final xpBase =
        int.tryParse(widget.xpBaseController.text.trim()) ?? widget.unit.xpBase;
    final penalty =
        int.tryParse(widget.penaltyController.text.trim()) ??
        widget.unit.wrongPenalty;
    const fieldStyle = TextStyle(fontFamily: kAdminFont, fontSize: 13);
    const labelStyle = TextStyle(fontFamily: kAdminFont, fontSize: 12);
    InputDecoration fieldDecoration(String label) => InputDecoration(
      labelText: label,
      labelStyle: labelStyle,
      isDense: true,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
    );
    return AlertDialog(
      title: const Text(
        'نقاط تمرين الوحدة',
        style: TextStyle(
          fontFamily: kAdminFont,
          fontSize: 16,
          fontWeight: FontWeight.w800,
        ),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: widget.xpBaseController,
                    keyboardType: TextInputType.number,
                    autofocus: true,
                    onChanged: (_) => setState(() => _error = null),
                    style: fieldStyle,
                    decoration: fieldDecoration('نقاط الأساس'),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: widget.penaltyController,
                    keyboardType: TextInputType.number,
                    onChanged: (_) => setState(() => _error = null),
                    style: fieldStyle,
                    decoration: fieldDecoration('خصم الخطأ'),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: HaffarColors.primary.withValues(alpha: 0.06),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                'بلا أخطاء: ${xpBase + widget.rewardSum} نقطة '
                '($xpBase أساس + ${widget.rewardSum} نقاط الأسئلة) '
                '• كل خطأ يخصم $penalty نقطة',
                style: const TextStyle(
                  fontFamily: kAdminFont,
                  fontSize: 12,
                  height: 1.5,
                  fontWeight: FontWeight.w600,
                  color: HaffarColors.primaryDark,
                ),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                style: const TextStyle(
                  fontFamily: kAdminFont,
                  fontSize: 11,
                  color: HaffarColors.error,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('إلغاء', style: TextStyle(fontFamily: kAdminFont)),
        ),
        TextButton(
          onPressed: () {
            final values = parseValues();
            if (values == null) {
              setState(
                () => _error =
                    'اكتب النقاط داخل الحدود (أساس 0..9999، خصم 0..999)',
              );
              return;
            }
            Navigator.of(context).pop(values);
          },
          child: const Text(
            'حفظ',
            style: TextStyle(
              fontFamily: kAdminFont,
              fontWeight: FontWeight.w700,
              color: HaffarColors.primary,
            ),
          ),
        ),
      ],
    );
  }
}

/// Two-mode editor for the unit exercise (تمرين الوحدة): fixed random
/// count or pinned questions. Embeds the shared [QuizDeliveryCard] and
/// pops `(quizSize, quizIds)` — the caller persists via
/// [ContentAdminRepository.updateUnitQuiz].
class _UnitQuizDialog extends StatefulWidget {
  final Unit unit;
  final List<Question> questions;
  final QuizDeliveryMode initialMode;
  final TextEditingController sizeController;
  final List<String> initialSelected;

  const _UnitQuizDialog({
    required this.unit,
    required this.questions,
    required this.initialMode,
    required this.sizeController,
    required this.initialSelected,
  });

  @override
  State<_UnitQuizDialog> createState() => _UnitQuizDialogState();
}

class _UnitQuizDialogState extends State<_UnitQuizDialog> {
  late QuizDeliveryMode _mode = widget.initialMode;
  late List<String> _selected = widget.initialSelected;
  String? _error;

  @override
  Widget build(BuildContext context) {
    // Never render the quiz editor for a scoped content editor — the button
    // and [_editUnitQuiz] are already gated; this is the last line of defence.
    if (context.watch<SessionProvider>().adminRole?.canEditQuizzes != true) {
      return const SizedBox.shrink();
    }
    return AlertDialog(
      title: const Text(
        'أسئلة تمرين الوحدة',
        style: TextStyle(
          fontFamily: kAdminFont,
          fontSize: 16,
          fontWeight: FontWeight.w800,
        ),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            QuizDeliveryCard(
              questions: widget.questions,
              mode: _mode,
              sizeController: widget.sizeController,
              selectedIds: _selected,
              busy: false,
              showSave: false,
              title: null,
              onModeChanged: (mode) => setState(() {
                _error = null;
                _mode = mode;
              }),
              onTogglePinned: (id) => setState(() {
                _error = null;
                if (_selected.contains(id)) {
                  _selected = List.of(_selected)..remove(id);
                } else {
                  _selected = List.of(_selected)..add(id);
                }
              }),
              onSizeDelta: (delta) => setState(() {
                final current =
                    int.tryParse(widget.sizeController.text.trim()) ?? 0;
                widget.sizeController.text = ((current + delta).clamp(
                  1,
                  200,
                )).toString();
              }),
              onSave: () {},
            ),
            if (_error != null) ...[
              const SizedBox(height: 8),
              Text(
                _error!,
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontFamily: kAdminFont,
                  fontSize: 11,
                  color: HaffarColors.error,
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('إلغاء', style: TextStyle(fontFamily: kAdminFont)),
        ),
        TextButton(
          onPressed: () {
            final (:error, quizSize: size, quizIds: ids) = resolveQuizDelivery(
              mode: _mode,
              sizeController: widget.sizeController,
              selectedIds: _selected,
            );
            if (error != null) {
              setState(() => _error = error);
              return;
            }
            Navigator.of(context).pop((size, ids));
          },
          child: const Text(
            'حفظ',
            style: TextStyle(
              fontFamily: kAdminFont,
              fontWeight: FontWeight.w700,
              color: HaffarColors.primary,
            ),
          ),
        ),
      ],
    );
  }
}
