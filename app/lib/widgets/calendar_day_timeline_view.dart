import 'dart:math';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';

import '../logic/app_clock.dart';
import '../logic/calendar_day_task.dart';
import '../logic/calendar_timeline_layout_engine.dart';
import '../logic/civil_day.dart';
import '../logic/day_plan_provider.dart';
import '../logic/day_plan_solver.dart';
import '../logic/l10n_extension.dart';
import '../logic/task_instance.dart';
import '../logic/task_schedule.dart';
import '../logic/timeline_placement_calculator.dart';
import '../logic/user_settings.dart';
import '../logic/user_settings_repository.dart';
import '../screens/create_task_screen.dart';
import 'calendar_day_details_sheet.dart';
import 'day_plan_banner.dart';
import 'running_behind_sheet.dart';
import 'time_blocks_editor_sheet.dart';
import 'timeline_task_card.dart';

export '../logic/calendar_timeline_layout_engine.dart'
    show CalendarTimelineLayoutEngine, TimelineLayoutItem;
export '../logic/timeline_placement_calculator.dart' show TaskTimePlacement;

/// Interactive daily timeline view displaying tasks from midnight to midnight (00:00 - 24:00).
/// Supports horizontal swiping between days with peeking on mobile and multi-day (up to 7 days)
/// side-by-side display on wide screens.
class CalendarDayTimelineView extends ConsumerStatefulWidget {
  final CivilDay initialDay;
  final VoidCallback onBackToMonth;
  final List<TaskInstance> instances;
  final List<TaskSchedule> schedules;
  final String? currentUserId;
  final CivilDay today;
  final UserSettings? userSettings;
  final bool embedded;
  final ValueChanged<CivilDay>? onDayChanged;

  const CalendarDayTimelineView({
    super.key,
    required this.initialDay,
    required this.onBackToMonth,
    required this.instances,
    required this.schedules,
    this.currentUserId,
    required this.today,
    this.userSettings,
    this.monthTaskCache,
    this.embedded = false,
    this.onDayChanged,
  });

  final CalendarMonthTaskCache? monthTaskCache;

  @override
  ConsumerState<CalendarDayTimelineView> createState() =>
      CalendarDayTimelineViewState();
}

class CalendarDayTimelineViewState
    extends ConsumerState<CalendarDayTimelineView> {
  static final DateTime _anchorDate = DateTime.utc(2000, 1, 1);
  static const double _hourHeight = 60.0;
  static const double _hourGutterWidth = 52.0;

  late int _currentPageIndex;
  late ScrollController _verticalScrollController;
  PageController? _pageController;
  PageController? _headerController;

  int _visibleDays = 1;
  double _viewportFraction = 0.85;
  bool _hasScrolledInitially = false;
  int? _programmaticPageTarget;

  static int dayToIndex(CivilDay day) {
    return day.toUtcDateTime().difference(_anchorDate).inDays;
  }

  static CivilDay indexToDay(int index) {
    final dt = _anchorDate.add(Duration(days: index));
    return CivilDay.fromDateTime(dt);
  }

  @override
  void initState() {
    super.initState();
    _currentPageIndex = dayToIndex(widget.initialDay);
    _verticalScrollController = ScrollController();
    _pageController = PageController(
      initialPage: _currentPageIndex,
      viewportFraction: _viewportFraction,
    );
    _headerController = PageController(
      initialPage: _currentPageIndex,
      viewportFraction: _viewportFraction,
    );
    _pageController!.addListener(_onPageScroll);
  }

  @visibleForTesting
  int get visibleDays => _visibleDays;

  @visibleForTesting
  double get viewportFraction => _viewportFraction;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!widget.embedded) {
      final screenWidth = MediaQuery.sizeOf(context).width;
      _updateControllers(screenWidth);
    }
  }

  @override
  void didUpdateWidget(covariant CalendarDayTimelineView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final targetIndex = dayToIndex(widget.initialDay);
    if (oldWidget.initialDay != widget.initialDay &&
        targetIndex != _currentPageIndex) {
      _currentPageIndex = targetIndex;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _currentPageIndex != targetIndex) return;
        if (_pageController != null && _pageController!.hasClients) {
          _pageController!.jumpToPage(targetIndex);
        }
        if (_headerController != null && _headerController!.hasClients) {
          _headerController!.jumpToPage(targetIndex);
        }
      });
    }
  }

  @override
  void dispose() {
    _pageController?.removeListener(_onPageScroll);
    _verticalScrollController.dispose();
    _pageController?.dispose();
    _headerController?.dispose();
    super.dispose();
  }

  void _updateControllers(double screenWidth) {
    final int newVisibleDays;
    final double newViewportFraction;

    if (screenWidth >= 1150) {
      newVisibleDays = 7;
      newViewportFraction = 1.0 / 7;
    } else if (screenWidth >= 850) {
      newVisibleDays = 5;
      newViewportFraction = 1.0 / 5;
    } else if (screenWidth >= 600) {
      newVisibleDays = 3;
      newViewportFraction = 1.0 / 3;
    } else {
      newVisibleDays = 1;
      newViewportFraction = 0.85;
    }

    if (_visibleDays != newVisibleDays ||
        (_viewportFraction - newViewportFraction).abs() > 0.001) {
      _visibleDays = newVisibleDays;
      _viewportFraction = newViewportFraction;

      final oldPageController = _pageController;
      final oldHeaderController = _headerController;
      oldPageController?.removeListener(_onPageScroll);

      _pageController = PageController(
        initialPage: _currentPageIndex,
        viewportFraction: _viewportFraction,
      );
      _headerController = PageController(
        initialPage: _currentPageIndex,
        viewportFraction: _viewportFraction,
      );

      _pageController!.addListener(_onPageScroll);

      WidgetsBinding.instance.addPostFrameCallback((_) {
        oldPageController?.dispose();
        oldHeaderController?.dispose();
      });
    }
  }

  void _onPageScroll() {
    if (_headerController != null &&
        _headerController!.hasClients &&
        _pageController != null &&
        _pageController!.hasClients) {
      if ((_headerController!.offset - _pageController!.offset).abs() > 0.1) {
        _headerController!.jumpTo(_pageController!.offset);
      }
    }
  }

  List<CalendarDayTask> _getTasksForDay(CivilDay day) {
    final cache = widget.monthTaskCache ?? sharedCalendarMonthTaskCache;
    final monthDate = DateTime(day.year, day.month, 1);
    final monthMap = cache.getMonthTaskMap(
      monthDate: monthDate,
      instances: widget.instances,
      schedules: widget.schedules,
      currentUserId: widget.currentUserId,
      today: widget.today,
    );
    return monthMap[day] ?? const [];
  }

  void _initialScrollToRelevantTime() {
    if (_hasScrolledInitially || !_verticalScrollController.hasClients) return;
    _hasScrolledInitially = true;

    final initialDay = widget.initialDay;
    final isToday = initialDay == widget.today;
    final tasks = _getTasksForDay(initialDay);

    int earliestMinute = 7 * 60; // default 7:00 AM
    if (isToday) {
      final now = AppClock.now;
      final curMinute = now.hour * 60 + now.minute;
      earliestMinute = curMinute;
    }

    if (tasks.isNotEmpty) {
      final taskMins =
          tasks.map(CalendarTimelineLayoutEngine.getStartMinute).toList()
            ..sort();
      final earliestTaskMin = taskMins.first;
      if (isToday) {
        earliestMinute = min(earliestMinute, earliestTaskMin);
      } else {
        earliestMinute = earliestTaskMin;
      }
    }

    // Scroll ~60 minutes before the earliest time
    final maxScroll = _verticalScrollController.hasClients
        ? _verticalScrollController.position.maxScrollExtent
        : (24 * _hourHeight);
    final targetOffset = (earliestMinute - 60.0).clamp(0.0, maxScroll);
    _verticalScrollController.jumpTo(targetOffset);
  }

  void jumpToToday() {
    final todayIndex = dayToIndex(widget.today);
    _goToDayIndex(todayIndex);

    if (_verticalScrollController.hasClients) {
      final now = AppClock.now;
      final curMinute = now.hour * 60 + now.minute;
      final maxScroll = _verticalScrollController.position.maxScrollExtent;
      final targetOffset = (curMinute - 60.0).clamp(0.0, maxScroll);
      _verticalScrollController.animateTo(
        targetOffset,
        duration: const Duration(milliseconds: 300),
        curve: Curves.easeOutCubic,
      );
    }
  }

  void _goToDayIndex(int index) {
    if (_pageController != null && _pageController!.hasClients) {
      if ((index - _currentPageIndex).abs() > _visibleDays * 2) {
        _programmaticPageTarget = null;
        setState(() {
          _currentPageIndex = index;
        });
        _pageController!.jumpToPage(index);
        if (_headerController != null && _headerController!.hasClients) {
          _headerController!.jumpToPage(index);
        }
        widget.onDayChanged?.call(indexToDay(index));
        return;
      }
      _programmaticPageTarget = index;
      _pageController!
          .animateToPage(
            index,
            duration: const Duration(milliseconds: 300),
            curve: Curves.easeInOutCubic,
          )
          .whenComplete(() {
            if (_programmaticPageTarget == index) {
              _programmaticPageTarget = null;
            }
          });
    } else {
      setState(() {
        _currentPageIndex = index;
      });
      widget.onDayChanged?.call(indexToDay(index));
    }
  }

  void _goToPrevious() {
    final step = _visibleDays == 1 ? 1 : _visibleDays;
    _goToDayIndex(max(0, _currentPageIndex - step));
  }

  void _goToNext() {
    final step = _visibleDays == 1 ? 1 : _visibleDays;
    _goToDayIndex(_currentPageIndex + step);
  }

  // Precomputed once per build to avoid rescanning all instances per visible day column (N3)
  UserSettings? _cachedEffectiveSettings;
  Map<String, TaskSchedule> _cachedScheduleMap = const {};
  List<TaskInstance> _cachedAttributableInstances = const [];
  Map<String, DateTime> _cachedLastCompletionByScheduleId = const {};

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final locale = Localizations.localeOf(context).toString();
    final currentDay = indexToDay(_currentPageIndex);
    final monthYearTitle = DateFormat.yMMMM(
      locale,
    ).format(currentDay.toDateTime());

    _cachedEffectiveSettings =
        widget.userSettings ?? ref.watch(userSettingsProvider).value;
    final hasAnyBlocks =
        _cachedEffectiveSettings != null &&
        (_cachedEffectiveSettings!.hasConfiguredTimeBlocks ||
            (_cachedEffectiveSettings!.dailyBlockOverrides?.isNotEmpty ==
                true));
    if (hasAnyBlocks) {
      _cachedScheduleMap = <String, TaskSchedule>{
        for (final s in widget.schedules) s.id: s,
      };
      final attributable = <TaskInstance>[];
      final lastCompletion = <String, DateTime>{};
      for (final inst in widget.instances) {
        if (inst.status == TaskStatus.completed) {
          final completedAt = inst.completedAt ?? inst.updatedAt;
          final existing = lastCompletion[inst.scheduleId];
          if (existing == null || completedAt.isAfter(existing)) {
            lastCompletion[inst.scheduleId] = completedAt;
          }
        }
        if (isInstanceAttributableToUserForPlan(inst, widget.currentUserId)) {
          attributable.add(inst);
        }
      }
      _cachedAttributableInstances = attributable;
      _cachedLastCompletionByScheduleId = lastCompletion;
    } else {
      _cachedScheduleMap = const {};
      _cachedAttributableInstances = const [];
      _cachedLastCompletionByScheduleId = const {};
    }

    if (!_hasScrolledInitially) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _initialScrollToRelevantTime();
      });
    }

    Widget buildBody() {
      return Column(
        children: [
          if (!widget.embedded) ...[
            // Top Toolbar
            _buildTopToolbar(theme, monthYearTitle),
            const Divider(height: 1, thickness: 0.5),
          ],

          // Pinned Day Headers Row
          _buildPinnedDayHeaders(theme, locale),
          const Divider(height: 1, thickness: 0.5),

          if (!widget.embedded && !currentDay.isBefore(widget.today))
            DayPlanBanner(
              day: currentDay,
              margin: const EdgeInsets.fromLTRB(12, 8, 12, 4),
            ),

          // Vertical Scrollable 24-Hour Timeline (1h == 60px fixed slot scale)
          Expanded(
            child: MediaQuery.withClampedTextScaling(
              maxScaleFactor: 1.2,
              child: SingleChildScrollView(
                controller: _verticalScrollController,
                child: SizedBox(
                  height: 24 * _hourHeight,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Left Hour Gutter
                      _buildHourGutter(theme, locale),

                      // Horizontal Day Pages
                      Expanded(
                        child: PageView.builder(
                          key: const Key('calendar_day_timeline_pageview'),
                          controller: _pageController,
                          onPageChanged: (pageIndex) {
                            if (_programmaticPageTarget != null &&
                                pageIndex != _programmaticPageTarget) {
                              return;
                            }
                            if (_programmaticPageTarget == pageIndex) {
                              _programmaticPageTarget = null;
                            }
                            if (pageIndex == _currentPageIndex) return;
                            setState(() {
                              _currentPageIndex = pageIndex;
                            });
                            widget.onDayChanged?.call(indexToDay(pageIndex));
                          },
                          itemBuilder: (context, dayIndex) {
                            final day = indexToDay(dayIndex);
                            final isToday = day == widget.today;
                            final tasks = _getTasksForDay(day);

                            return _buildDayColumn(theme, day, isToday, tasks);
                          },
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      );
    }

    if (widget.embedded) {
      return LayoutBuilder(
        builder: (context, constraints) {
          if (constraints.hasBoundedWidth && constraints.maxWidth > 0) {
            final targetWidth = constraints.maxWidth;
            final desiredDays = targetWidth >= 1150
                ? 7
                : targetWidth >= 850
                ? 5
                : targetWidth >= 600
                ? 3
                : 1;
            if (desiredDays != _visibleDays) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted) return;
                setState(() {
                  _updateControllers(targetWidth);
                });
              });
            }
          }
          return Material(color: theme.colorScheme.surface, child: buildBody());
        },
      );
    }

    return Scaffold(
      backgroundColor: theme.colorScheme.surface,
      body: buildBody(),
    );
  }

  Widget _buildTopToolbar(ThemeData theme, String monthYearTitle) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      color: theme.colorScheme.surface,
      child: Row(
        children: [
          IconButton(
            key: const Key('calendar_back_to_month_button'),
            icon: const Icon(Icons.arrow_back),
            tooltip: context.l10n.calendarBackToMonth,
            onPressed: widget.onBackToMonth,
          ),
          const SizedBox(width: 4),
          Expanded(
            child: Text(
              monthYearTitle,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.bold,
              ),
            ),
          ),
          IconButton(
            icon: const Icon(Icons.chevron_left),
            visualDensity: VisualDensity.compact,
            tooltip: context.l10n.calendarPreviousDay,
            onPressed: _goToPrevious,
          ),
          IconButton(
            icon: const Icon(Icons.chevron_right),
            visualDensity: VisualDensity.compact,
            tooltip: context.l10n.calendarNextDay,
            onPressed: _goToNext,
          ),
          TextButton.icon(
            key: const Key('calendar_timeline_today_button'),
            icon: const Icon(Icons.today, size: 18),
            label: Text(context.l10n.calendarJumpToToday),
            onPressed: jumpToToday,
          ),
          if (indexToDay(_currentPageIndex) == widget.today)
            IconButton(
              key: const Key('calendar_timeline_running_behind_button'),
              icon: const Icon(Icons.schedule_send_outlined, size: 20),
              visualDensity: VisualDensity.compact,
              tooltip: context.l10n.runningBehindButtonLabel,
              onPressed: () => RunningBehindSheet.show(context),
            ),
          IconButton(
            icon: const Icon(Icons.add),
            visualDensity: VisualDensity.compact,
            tooltip: context.l10n.addTaskTooltip,
            onPressed: () {
              Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) =>
                      const CreateTaskScreen(defaultToRepeating: false),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildPinnedDayHeaders(ThemeData theme, String locale) {
    return SizedBox(
      height: 58,
      child: Row(
        children: [
          SizedBox(
            width: _hourGutterWidth,
            child: Center(
              child: Icon(
                Icons.schedule,
                size: 16,
                color: theme.colorScheme.onSurfaceVariant.withValues(
                  alpha: 0.6,
                ),
              ),
            ),
          ),
          Expanded(
            child: PageView.builder(
              controller: _headerController,
              physics: const NeverScrollableScrollPhysics(),
              itemBuilder: (context, dayIndex) {
                final day = indexToDay(dayIndex);
                final isToday = day == widget.today;

                final weekdayStr = DateFormat.E(
                  locale,
                ).format(day.toDateTime());

                return InkWell(
                  key: Key(
                    'timeline_day_header_${day.year}_${day.month}_${day.day}',
                  ),
                  onTap: () => CalendarDayDetailsSheet.show(context, day: day),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 4,
                    ),
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 4,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        color: isToday
                            ? theme.colorScheme.primaryContainer.withValues(
                                alpha: 0.3,
                              )
                            : null,
                        border: isToday
                            ? Border.all(
                                color: theme.colorScheme.primary,
                                width: 1.5,
                              )
                            : Border.all(
                                color: theme.colorScheme.outlineVariant
                                    .withValues(alpha: 0.3),
                                width: 0.5,
                              ),
                      ),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Text(
                              weekdayStr.toUpperCase(),
                              style: theme.textTheme.labelSmall?.copyWith(
                                fontSize: 10,
                                fontWeight: FontWeight.bold,
                                color: isToday
                                    ? theme.colorScheme.primary
                                    : theme.colorScheme.onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: [
                                Text(
                                  '${day.day}',
                                  style: theme.textTheme.titleSmall?.copyWith(
                                    fontWeight: isToday
                                        ? FontWeight.bold
                                        : FontWeight.w600,
                                    color: isToday
                                        ? theme.colorScheme.primary
                                        : theme.colorScheme.onSurface,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildHourGutter(ThemeData theme, String locale) {
    return SizedBox(
      width: _hourGutterWidth,
      height: 24 * _hourHeight,
      child: Stack(
        children: [
          for (int h = 0; h <= 24; h++) ...[
            Positioned(
              top: h * _hourHeight - 8,
              left: 4,
              right: 4,
              child: Text(
                _formatHour(h, locale),
                textAlign: TextAlign.right,
                style: theme.textTheme.labelSmall?.copyWith(
                  fontSize: 10,
                  color: theme.colorScheme.onSurfaceVariant.withValues(
                    alpha: 0.7,
                  ),
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  String _formatHour(int hour, String locale) {
    final dt = DateTime(2000, 1, 1, hour % 24);
    return DateFormat.j(locale).format(dt);
  }

  DayPlanResult? _computeDayPlanForTimeline(CivilDay day) {
    final settings = _cachedEffectiveSettings;
    if (settings == null) return null;
    final hasDateOverride =
        settings.dailyBlockOverrides?.containsKey(day.toIso8601String()) ==
        true;
    if (!settings.hasConfiguredTimeBlocks && !hasDateOverride) {
      return null;
    }

    return const DayPlanSolver().planDay(
      day: day,
      instances: _cachedAttributableInstances,
      schedulesById: _cachedScheduleMap,
      settings: settings,
      lastCompletionByScheduleId: _cachedLastCompletionByScheduleId,
    );
  }

  List<Widget> _buildProtectedBlockBands(
    ThemeData theme,
    CivilDay day,
    List<DayPlanBlockSpan> blockSpans,
  ) {
    if (blockSpans.isEmpty) return const [];
    final l10n = context.l10n;
    final dayKey = day.toIso8601String();
    return [
      for (final span in blockSpans)
        Positioned(
          top: span.startMinute * 1.0,
          height: max(12.0, span.durationMinutes * 1.0),
          left: 0,
          right: 0,
          child: IgnorePointer(
            child: Builder(
              builder: (context) {
                final block = span.block;
                final isSoft = block.protection == TimeBlockProtection.soft;
                final accent = TimeBlockVisuals.accentColorFor(
                  block.category,
                  theme.colorScheme,
                );
                final showLabel = span.durationMinutes >= 28;
                return Container(
                  key: Key(
                    'timeline_block_${dayKey}_${block.id}_${span.startMinute}_${span.endMinute}',
                  ),
                  decoration: BoxDecoration(
                    color: accent.withValues(alpha: isSoft ? 0.10 : 0.08),
                    border: Border(
                      left: BorderSide(
                        color: accent.withValues(alpha: isSoft ? 0.75 : 0.5),
                        width: isSoft ? 3.0 : 2.5,
                      ),
                      top: BorderSide(
                        color: accent.withValues(alpha: 0.25),
                        width: 0.5,
                      ),
                      bottom: BorderSide(
                        color: accent.withValues(alpha: 0.25),
                        width: 0.5,
                      ),
                    ),
                  ),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  child: showLabel
                      ? Align(
                          alignment: Alignment.topLeft,
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                TimeBlockVisuals.iconFor(block.category),
                                size: 13,
                                color: accent.withValues(alpha: 0.85),
                              ),
                              const SizedBox(width: 4),
                              Flexible(
                                child: Text(
                                  block.label,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.labelSmall?.copyWith(
                                    fontSize: 10,
                                    fontWeight: FontWeight.w600,
                                    color: accent.withValues(alpha: 0.9),
                                  ),
                                ),
                              ),
                              if (isSoft) ...[
                                const SizedBox(width: 4),
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 4,
                                    vertical: 0.5,
                                  ),
                                  decoration: BoxDecoration(
                                    color: accent.withValues(alpha: 0.18),
                                    borderRadius: BorderRadius.circular(4),
                                  ),
                                  child: Text(
                                    l10n.dayPlanSoftBadge,
                                    style: theme.textTheme.labelSmall?.copyWith(
                                      fontSize: 9,
                                      fontWeight: FontWeight.bold,
                                      color: accent,
                                    ),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        )
                      : null,
                );
              },
            ),
          ),
        ),
    ];
  }

  Widget _buildDayColumn(
    ThemeData theme,
    CivilDay day,
    bool isToday,
    List<CalendarDayTask> tasks,
  ) {
    final isMobilePeeking = _visibleDays == 1;
    final dayPlan = _computeDayPlanForTimeline(day);
    final plannedSlotsById = dayPlan == null
        ? null
        : <String, DayPlanSlot>{
            for (final slot in dayPlan.slots) slot.instance.id: slot,
          };

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: isMobilePeeking ? 4.0 : 2.0),
      child: Container(
        decoration: BoxDecoration(
          color: theme.colorScheme.surface,
          borderRadius: isMobilePeeking ? BorderRadius.circular(12) : null,
          border: Border(
            left: BorderSide(
              color: theme.colorScheme.outlineVariant.withValues(alpha: 0.3),
              width: 0.5,
            ),
            right: isMobilePeeking
                ? BorderSide(
                    color: theme.colorScheme.outlineVariant.withValues(
                      alpha: 0.3,
                    ),
                    width: 0.5,
                  )
                : BorderSide.none,
          ),
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final columnWidth = constraints.maxWidth;

            return Stack(
              clipBehavior: Clip.hardEdge,
              children: [
                // Shaded Protected Time Blocks (Sleep, Work, School, Soft Fun)
                if (dayPlan != null)
                  ..._buildProtectedBlockBands(theme, day, dayPlan.blocks),

                // Hour Grid Lines
                for (int h = 0; h <= 24; h++) ...[
                  Positioned(
                    top: h * _hourHeight,
                    left: 0,
                    right: 0,
                    child: Divider(
                      height: 1,
                      thickness: 0.5,
                      color: theme.colorScheme.outlineVariant.withValues(
                        alpha: 0.35,
                      ),
                    ),
                  ),
                  if (h < 24)
                    Positioned(
                      top: (h + 0.5) * _hourHeight,
                      left: 0,
                      right: 0,
                      child: Divider(
                        height: 1,
                        thickness: 0.25,
                        color: theme.colorScheme.outlineVariant.withValues(
                          alpha: 0.15,
                        ),
                      ),
                    ),
                ],

                // Current Time Red/Primary Indicator Line
                if (isToday) _buildCurrentTimeIndicator(theme),

                // Layout Overlapping Tasks
                ..._layoutTimelineTasks(
                  day,
                  tasks,
                  columnWidth,
                  plannedSlotsByInstanceId: plannedSlotsById,
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildCurrentTimeIndicator(ThemeData theme) {
    final now = AppClock.now;
    final curMin = now.hour * 60 + now.minute;
    final top = curMin * 1.0;

    return Positioned(
      top: top - 4,
      left: 0,
      right: 0,
      child: Row(
        children: [
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: theme.colorScheme.primary,
            ),
          ),
          Expanded(
            child: Container(height: 2, color: theme.colorScheme.primary),
          ),
        ],
      ),
    );
  }

  /// Computes optimal start and end minutes for each task on the timeline:
  /// - Each task initially appears at its scheduled start time and extends for its estimated duration.
  /// - To prevent/minimize overlaps, tasks are pushed further down as long as they do not extend past their due dates.
  /// - Tasks with tighter deadlines are prioritized to stay earlier.
  @visibleForTesting
  static List<TaskTimePlacement> computeTaskPlacements(
    List<CalendarDayTask> tasks, {
    required int Function(CalendarDayTask) getStartMinute,
    required int Function(CalendarDayTask) getDueMinute,
    required int Function(CalendarDayTask) getDurationMinutes,
  }) => TimelinePlacementCalculator.computePlacements(
    tasks,
    getStartMinute: getStartMinute,
    getDueMinute: getDueMinute,
    getDurationMinutes: getDurationMinutes,
  );

  List<Widget> _layoutTimelineTasks(
    CivilDay day,
    List<CalendarDayTask> tasks,
    double availableWidth, {
    Map<String, DayPlanSlot>? plannedSlotsByInstanceId,
  }) {
    final layoutItems = CalendarTimelineLayoutEngine.layoutTasks(
      tasks,
      availableWidth,
      plannedSlotsByInstanceId: plannedSlotsByInstanceId,
    );
    return [
      for (final item in layoutItems)
        Positioned(
          left: item.left,
          width: item.width,
          top: item.top,
          height: item.height,
          child: TimelineTaskCard(
            day: day,
            task: item.task,
            cardHeight: item.height,
            cardWidth: item.width,
          ),
        ),
    ];
  }
}
