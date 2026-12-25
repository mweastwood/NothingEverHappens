import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../logic/app_clock.dart';
import '../logic/l10n_extension.dart';
import '../logic/user_settings.dart';
import '../logic/user_settings_repository.dart';
import 'app_snackbar.dart';

/// Helper metadata for rendering a [TimeBlockCategory] consistently across
/// settings, editor sheets, and the calendar timeline.
abstract final class TimeBlockVisuals {
  static IconData iconFor(TimeBlockCategory category) {
    switch (category) {
      case TimeBlockCategory.sleep:
        return Icons.bedtime_outlined;
      case TimeBlockCategory.work:
        return Icons.work_outline;
      case TimeBlockCategory.school:
        return Icons.school_outlined;
      case TimeBlockCategory.fun:
        return Icons.celebration_outlined;
      case TimeBlockCategory.commute:
        return Icons.directions_car_outlined;
      case TimeBlockCategory.custom:
        return Icons.schedule_outlined;
    }
  }

  static Color accentColorFor(TimeBlockCategory category, ColorScheme scheme) {
    switch (category) {
      case TimeBlockCategory.sleep:
        return scheme.secondary;
      case TimeBlockCategory.work:
        return scheme.primary;
      case TimeBlockCategory.school:
        return scheme.tertiary;
      case TimeBlockCategory.fun:
        return Colors.amber.shade700;
      case TimeBlockCategory.commute:
        return scheme.outline;
      case TimeBlockCategory.custom:
        return scheme.onSurfaceVariant;
    }
  }

  static String categoryLabel(BuildContext context, TimeBlockCategory cat) {
    final l10n = context.l10n;
    switch (cat) {
      case TimeBlockCategory.sleep:
        return l10n.blockCategorySleep;
      case TimeBlockCategory.work:
        return l10n.blockCategoryWork;
      case TimeBlockCategory.school:
        return l10n.blockCategorySchool;
      case TimeBlockCategory.fun:
        return l10n.blockCategoryFun;
      case TimeBlockCategory.commute:
        return l10n.blockCategoryCommute;
      case TimeBlockCategory.custom:
        return l10n.blockCategoryCustom;
    }
  }

  static String formatMinute(BuildContext context, int minuteOfDay) {
    final clamped = minuteOfDay.clamp(0, 1440);
    final h24 = (clamped ~/ 60) % 24;
    final m = clamped % 60;
    return MaterialLocalizations.of(context).formatTimeOfDay(
      TimeOfDay(hour: h24, minute: m),
      alwaysUse24HourFormat: MediaQuery.alwaysUse24HourFormatOf(context),
    );
  }

  static String formatDays(BuildContext context, Set<int> daysOfWeek) {
    final l10n = context.l10n;
    if (daysOfWeek.length == 7) return l10n.blockDaysEveryDay;
    if (daysOfWeek.length == 5 &&
        daysOfWeek.containsAll(DailyTimeBlock.weekdays)) {
      return l10n.blockDaysWeekdays;
    }
    if (daysOfWeek.length == 2 &&
        daysOfWeek.containsAll(DailyTimeBlock.weekends)) {
      return l10n.blockDaysWeekends;
    }
    final locale = Localizations.localeOf(context).toString();
    final dayFmt = DateFormat.E(locale);
    final sorted = daysOfWeek.toList()..sort();
    // 2024-01-01 is a Monday (ISO weekday 1)
    return sorted
        .where((d) => d >= 1 && d <= 7)
        .map((d) => dayFmt.format(DateTime(2024, 1, d)))
        .join(', ');
  }
}

/// Interactive bottom sheet for configuring protected daily life blocks
/// (Sleep, Work, School, soft-protected Fun, Commute, Custom) and the
/// breathing-room planning buffer.
class TimeBlocksEditorSheet extends ConsumerStatefulWidget {
  final UserSettings settings;

  const TimeBlocksEditorSheet({super.key, required this.settings});

  static Future<void> show(
    BuildContext context, {
    required UserSettings settings,
  }) {
    final theme = Theme.of(context);
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: theme.colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (_) => TimeBlocksEditorSheet(settings: settings),
    );
  }

  @override
  ConsumerState<TimeBlocksEditorSheet> createState() =>
      _TimeBlocksEditorSheetState();
}

class _TimeBlocksEditorSheetState extends ConsumerState<TimeBlocksEditorSheet> {
  late List<DailyTimeBlock> _blocks;
  late double _bufferRatio;
  bool _isSaving = false;

  @override
  void initState() {
    super.initState();
    _blocks = List<DailyTimeBlock>.from(widget.settings.timeBlocks ?? const []);
    _bufferRatio = widget.settings.planningBufferRatio.clamp(0.0, 0.5);
  }

  UserSettings get _previewSettings => widget.settings.copyWith(
    timeBlocks: _blocks,
    clearTimeBlocks: _blocks.isEmpty,
    planningBufferRatio: _bufferRatio,
  );

  void _loadStarterTemplate() {
    setState(() {
      _blocks = DailyTimeBlock.defaultBlocks();
    });
  }

  Future<void> _openBlockEditor({DailyTimeBlock? existing, int? index}) async {
    final result = await showDialog<DailyTimeBlock>(
      context: context,
      builder: (_) => _EditTimeBlockDialog(initialBlock: existing),
    );
    if (result == null || !mounted) return;
    setState(() {
      if (index != null && index >= 0 && index < _blocks.length) {
        _blocks[index] = result;
      } else {
        _blocks.add(result);
      }
    });
  }

  Future<void> _save() async {
    final repository = ref.read(userSettingsRepositoryProvider);
    if (repository == null) return;
    setState(() => _isSaving = true);
    try {
      await repository.updateSettings(_previewSettings);
      if (mounted) {
        Navigator.of(context).pop();
        AppSnackBar.show(
          context,
          content: Text(context.l10n.settingsSavedSuccessfully),
        );
      }
    } catch (e) {
      if (mounted) {
        AppSnackBar.show(
          context,
          content: Text('${context.l10n.errorOccurred}: $e'),
        );
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    final usableHours = _previewSettings.getEffectiveCapacityHoursForDate(
      AppClock.now,
    );
    final usableHoursText = usableHours.toStringAsFixed(1);
    final bufferPercent = (_bufferRatio * 100).round();

    return DraggableScrollableSheet(
      initialChildSize: 0.82,
      minChildSize: 0.5,
      maxChildSize: 0.95,
      expand: false,
      builder: (context, scrollController) {
        return Padding(
          padding: EdgeInsets.only(
            bottom: MediaQuery.viewInsetsOf(context).bottom,
          ),
          child: Column(
            children: [
              const SizedBox(height: 8),
              Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: theme.colorScheme.outlineVariant,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 12, 16, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            l10n.timeBlocksEditorTitle,
                            style: theme.textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                          const SizedBox(height: 2),
                          Text(
                            l10n.usableTodayPreview(usableHoursText),
                            key: const Key('usable_today_preview_text'),
                            style: theme.textTheme.labelLarge?.copyWith(
                              color: theme.colorScheme.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                    FilledButton.tonalIcon(
                      key: const Key('add_time_block_button'),
                      onPressed: () => _openBlockEditor(),
                      icon: const Icon(Icons.add, size: 18),
                      label: Text(l10n.addTimeBlockButton),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Text(
                  l10n.timeBlocksEditorSubtitle,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              const Divider(height: 1),
              Expanded(
                child: ListView(
                  controller: scrollController,
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                  children: [
                    if (_blocks.isEmpty) ...[
                      Card(
                        color: theme.colorScheme.surfaceContainerLow,
                        child: Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            children: [
                              Icon(
                                Icons.schedule_outlined,
                                size: 36,
                                color: theme.colorScheme.primary,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                l10n.protectedBlocksSectionHelper,
                                textAlign: TextAlign.center,
                                style: theme.textTheme.bodyMedium,
                              ),
                              const SizedBox(height: 12),
                              FilledButton.icon(
                                key: const Key('load_starter_schedule_button'),
                                onPressed: _loadStarterTemplate,
                                icon: const Icon(Icons.auto_fix_high, size: 18),
                                label: Text(l10n.useStarterScheduleButton),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ] else ...[
                      for (int i = 0; i < _blocks.length; i++)
                        _buildBlockCard(context, theme, _blocks[i], i),
                    ],
                    const SizedBox(height: 16),
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              l10n.planningBufferLabel(bufferPercent),
                              style: theme.textTheme.titleSmall?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              l10n.planningBufferHelper,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                            Slider(
                              key: const Key('planning_buffer_slider'),
                              value: _bufferRatio,
                              min: 0.0,
                              max: 0.50,
                              divisions: 10,
                              label: '$bufferPercent%',
                              onChanged: (v) {
                                setState(() => _bufferRatio = v);
                              },
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
                child: SizedBox(
                  width: double.infinity,
                  child: FilledButton.icon(
                    key: const Key('save_time_blocks_button'),
                    onPressed: _isSaving ? null : _save,
                    icon: _isSaving
                        ? const SizedBox(
                            height: 18,
                            width: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.check),
                    label: Text(l10n.saveScheduleButton),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Widget _buildBlockCard(
    BuildContext context,
    ThemeData theme,
    DailyTimeBlock block,
    int index,
  ) {
    final l10n = context.l10n;
    final accent = TimeBlockVisuals.accentColorFor(
      block.category,
      theme.colorScheme,
    );
    final isSoft = block.protection == TimeBlockProtection.soft;
    final rangeStr =
        '${TimeBlockVisuals.formatMinute(context, block.startMinute)} – ${TimeBlockVisuals.formatMinute(context, block.endMinute)}';

    return Card(
      key: Key('time_block_card_${block.id}'),
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
        child: Row(
          children: [
            Container(
              width: 38,
              height: 38,
              decoration: BoxDecoration(
                color: accent.withValues(alpha: 0.14),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Icon(
                TimeBlockVisuals.iconFor(block.category),
                color: accent,
                size: 20,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Flexible(
                        child: Text(
                          block.label,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: block.enabled
                                ? null
                                : theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: isSoft
                              ? Colors.amber.withValues(alpha: 0.18)
                              : theme.colorScheme.surfaceContainerHighest,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          isSoft
                              ? l10n.blockProtectionSoft
                              : l10n.blockProtectionHard,
                          style: theme.textTheme.labelSmall?.copyWith(
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                            color: isSoft
                                ? Colors.amber.shade900
                                : theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    block.wrapsOvernight
                        ? '$rangeStr (${l10n.blockOvernightTag}) · ${TimeBlockVisuals.formatDays(context, block.daysOfWeek)}'
                        : '$rangeStr · ${TimeBlockVisuals.formatDays(context, block.daysOfWeek)}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
            Switch(
              key: Key('time_block_toggle_${block.id}'),
              value: block.enabled,
              onChanged: (val) {
                setState(() {
                  _blocks[index] = block.copyWith(enabled: val);
                });
              },
            ),
            IconButton(
              key: Key('time_block_edit_${block.id}'),
              icon: const Icon(Icons.edit_outlined, size: 18),
              tooltip: l10n.editTimeBlockTooltip,
              visualDensity: VisualDensity.compact,
              onPressed: () => _openBlockEditor(existing: block, index: index),
            ),
            IconButton(
              key: Key('time_block_delete_${block.id}'),
              icon: const Icon(Icons.delete_outline, size: 18),
              tooltip: l10n.deleteTimeBlockTooltip,
              visualDensity: VisualDensity.compact,
              onPressed: () {
                setState(() {
                  _blocks.removeAt(index);
                });
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _EditTimeBlockDialog extends StatefulWidget {
  final DailyTimeBlock? initialBlock;

  const _EditTimeBlockDialog({this.initialBlock});

  @override
  State<_EditTimeBlockDialog> createState() => _EditTimeBlockDialogState();
}

class _EditTimeBlockDialogState extends State<_EditTimeBlockDialog> {
  late TextEditingController _labelController;
  late TimeBlockCategory _category;
  late TimeBlockProtection _protection;
  late Set<int> _daysOfWeek;
  late int _startMinute;
  late int _endMinute;
  bool _labelManuallyEdited = false;
  bool _initializedDefaultLabel = false;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialBlock;
    _category = initial?.category ?? TimeBlockCategory.work;
    _protection = initial?.protection ?? _category.defaultProtection;
    _daysOfWeek = Set<int>.from(initial?.daysOfWeek ?? DailyTimeBlock.weekdays);
    _startMinute = initial?.startMinute ?? 9 * 60;
    _endMinute = initial?.endMinute ?? 17 * 60;
    _labelController = TextEditingController(text: initial?.label ?? '');
    _labelManuallyEdited = initial != null;
    _initializedDefaultLabel = initial != null;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_initializedDefaultLabel) {
      _labelController.text = TimeBlockVisuals.categoryLabel(
        context,
        _category,
      );
      _initializedDefaultLabel = true;
    }
  }

  @override
  void dispose() {
    _labelController.dispose();
    super.dispose();
  }

  bool get _isZeroDuration => (_startMinute % 1440) == (_endMinute % 1440);

  Future<void> _pickTime({required bool isStart}) async {
    final initialMin = isStart ? _startMinute : _endMinute;
    final picked = await showTimePicker(
      context: context,
      initialTime: TimeOfDay(
        hour: (initialMin ~/ 60) % 24,
        minute: initialMin % 60,
      ),
    );
    if (picked == null || !mounted) return;
    setState(() {
      final mins = picked.hour * 60 + picked.minute;
      if (isStart) {
        _startMinute = mins;
      } else {
        _endMinute = mins == 0 ? 1440 : mins;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final l10n = context.l10n;
    final locale = Localizations.localeOf(context).toString();
    final narrowWeekdayFmt = DateFormat.EEEEE(locale);
    final isNew = widget.initialBlock == null;

    return AlertDialog(
      title: Text(isNew ? l10n.newTimeBlockTitle : l10n.editTimeBlockTitle),
      content: SingleChildScrollView(
        child: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                key: const Key('time_block_label_field'),
                controller: _labelController,
                decoration: InputDecoration(
                  labelText: l10n.blockLabelField,
                  border: const OutlineInputBorder(),
                ),
                onChanged: (_) => _labelManuallyEdited = true,
              ),
              const SizedBox(height: 14),
              Text(l10n.blockCategoryLabel, style: theme.textTheme.labelLarge),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final cat in TimeBlockCategory.values)
                    ChoiceChip(
                      key: Key('block_category_chip_${cat.name}'),
                      avatar: Icon(TimeBlockVisuals.iconFor(cat), size: 16),
                      label: Text(TimeBlockVisuals.categoryLabel(context, cat)),
                      selected: _category == cat,
                      onSelected: (_) {
                        setState(() {
                          _category = cat;
                          _protection = cat.defaultProtection;
                          if (!_labelManuallyEdited) {
                            _labelController.text =
                                TimeBlockVisuals.categoryLabel(context, cat);
                          }
                        });
                      },
                    ),
                ],
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const Key('block_start_time_button'),
                      onPressed: () => _pickTime(isStart: true),
                      icon: const Icon(Icons.access_time, size: 16),
                      label: Text(
                        '${l10n.blockStartTimeLabel}: ${TimeBlockVisuals.formatMinute(context, _startMinute)}',
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: OutlinedButton.icon(
                      key: const Key('block_end_time_button'),
                      onPressed: () => _pickTime(isStart: false),
                      icon: const Icon(Icons.access_time_filled, size: 16),
                      label: Text(
                        '${l10n.blockEndTimeLabel}: ${TimeBlockVisuals.formatMinute(context, _endMinute)}',
                      ),
                    ),
                  ),
                ],
              ),
              if (_isZeroDuration) ...[
                const SizedBox(height: 6),
                Text(
                  l10n.blockInvalidZeroDuration,
                  key: const Key('block_zero_duration_error'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.error,
                  ),
                ),
              ],
              const SizedBox(height: 14),
              Text(l10n.blockDaysLabel, style: theme.textTheme.labelLarge),
              const SizedBox(height: 6),
              Wrap(
                spacing: 4,
                children: [
                  for (int d = 1; d <= 7; d++)
                    FilterChip(
                      key: Key('block_day_chip_$d'),
                      // 2024-01-01 is a Monday (ISO weekday 1)
                      label: Text(
                        narrowWeekdayFmt.format(DateTime(2024, 1, d)),
                      ),
                      selected: _daysOfWeek.contains(d),
                      showCheckmark: false,
                      visualDensity: VisualDensity.compact,
                      onSelected: (selected) {
                        setState(() {
                          if (selected) {
                            _daysOfWeek.add(d);
                          } else if (_daysOfWeek.length > 1) {
                            _daysOfWeek.remove(d);
                          }
                        });
                      },
                    ),
                ],
              ),
              const SizedBox(height: 14),
              Text(
                l10n.blockProtectionLabel,
                style: theme.textTheme.labelLarge,
              ),
              const SizedBox(height: 6),
              SizedBox(
                width: double.infinity,
                child: SegmentedButton<TimeBlockProtection>(
                  key: const Key('block_protection_segmented'),
                  segments: [
                    ButtonSegment(
                      value: TimeBlockProtection.hard,
                      label: Text(l10n.blockProtectionHard),
                      icon: const Icon(Icons.lock_outline, size: 16),
                    ),
                    ButtonSegment(
                      value: TimeBlockProtection.soft,
                      label: Text(l10n.blockProtectionSoft),
                      icon: const Icon(Icons.shield_outlined, size: 16),
                    ),
                  ],
                  selected: {_protection},
                  onSelectionChanged: (sel) {
                    setState(() => _protection = sel.first);
                  },
                ),
              ),
              const SizedBox(height: 4),
              Text(
                _protection == TimeBlockProtection.soft
                    ? l10n.blockProtectionSoftHelper
                    : l10n.blockProtectionHardHelper,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(MaterialLocalizations.of(context).cancelButtonLabel),
        ),
        FilledButton(
          key: const Key('confirm_time_block_dialog_button'),
          onPressed: _isZeroDuration
              ? null
              : () {
                  final label = _labelController.text.trim().isNotEmpty
                      ? _labelController.text.trim()
                      : TimeBlockVisuals.categoryLabel(context, _category);
                  final id =
                      widget.initialBlock?.id ??
                      'block_${_category.name}_${DateTime.now().millisecondsSinceEpoch}';
                  Navigator.of(context).pop(
                    DailyTimeBlock(
                      id: id,
                      label: label,
                      category: _category,
                      daysOfWeek: Set<int>.from(_daysOfWeek),
                      startMinute: _startMinute,
                      endMinute: _endMinute,
                      protection: _protection,
                      enabled: widget.initialBlock?.enabled ?? true,
                    ),
                  );
                },
          child: Text(l10n.saveButton),
        ),
      ],
    );
  }
}
