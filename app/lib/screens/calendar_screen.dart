import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../logic/app_clock.dart';
import '../logic/auth_repository.dart';
import '../logic/calendar_day_task.dart' as calendar_logic;
import '../logic/civil_day.dart';
import '../logic/l10n_extension.dart';
import '../logic/label_repository.dart';
import '../logic/task_instance.dart';
import '../logic/task_label.dart';
import '../logic/task_repository.dart';
import '../logic/task_schedule.dart';
import '../logic/user_settings.dart';
import '../logic/user_settings_repository.dart';
import '../widgets/calendar_day_pane.dart';
import '../widgets/calendar_day_timeline_view.dart';
import '../widgets/calendar_month_card.dart';

export '../logic/calendar_day_task.dart';
export '../widgets/calendar_day_details_sheet.dart';
export '../widgets/calendar_day_pane.dart';
export '../widgets/calendar_day_timeline_view.dart';
export '../widgets/calendar_month_card.dart';
export '../widgets/calendar_task_details_sheet.dart';

/// Screen displaying a split calendar view with a calm label-dot month grid
/// paired with a live selected-day Agenda / Timeline pane.
class CalendarScreen extends ConsumerStatefulWidget {
  const CalendarScreen({super.key});

  @override
  ConsumerState<CalendarScreen> createState() => _CalendarScreenState();

  /// Computes a mapping of [CivilDay] to tasks (both concrete instances and projected recurring schedules)
  /// for the specified [monthDate].
  @visibleForTesting
  static Map<CivilDay, List<calendar_logic.CalendarDayTask>>
  computeMonthTaskMap(
    DateTime monthDate,
    List<TaskInstance> instances,
    List<TaskSchedule> schedules, {
    String? currentUserId,
    CivilDay? today,
  }) {
    return calendar_logic.computeMonthTaskMap(
      monthDate: monthDate,
      instances: instances,
      schedules: schedules,
      currentUserId: currentUserId,
      today: today,
    );
  }
}

class _CalendarScreenState extends ConsumerState<CalendarScreen> {
  static const int _pastMonths = 12;
  static const int _futureMonths = 24;
  static const int _maxCalendarRows = 6;

  late final DateTime _initialNow;
  late final List<DateTime> _months;
  late final int _currentMonthIndex;
  late final PageController _monthPageController;
  final GlobalKey _monthPaneKey = GlobalKey();
  final GlobalKey _dayPaneKey = GlobalKey();

  late int _visibleMonthIndex;
  late CivilDay _selectedDay;
  CalendarDayPaneMode _paneMode = CalendarDayPaneMode.agenda;
  bool _isTimelineExpanded = false;
  int? _programmaticMonthTarget;

  @override
  void initState() {
    super.initState();
    _initialNow = AppClock.now;
    _months = [
      for (int i = -_pastMonths; i <= _futureMonths; i++)
        DateTime(_initialNow.year, _initialNow.month + i, 1),
    ];
    _currentMonthIndex = _pastMonths;
    _visibleMonthIndex = _currentMonthIndex;
    _selectedDay = CivilDay.fromDateTime(_initialNow);
    // keepPage: false avoids PageStorage restoring a stale month index without
    // firing onPageChanged when HomeScreen unmounts/remounts CalendarScreen.
    _monthPageController = PageController(
      initialPage: _currentMonthIndex,
      keepPage: false,
    );
  }

  @override
  void dispose() {
    _monthPageController.dispose();
    super.dispose();
  }

  int? _indexForMonth(int year, int month) {
    for (int i = 0; i < _months.length; i++) {
      if (_months[i].year == year && _months[i].month == month) {
        return i;
      }
    }
    return null;
  }

  void _selectDay(CivilDay day) {
    setState(() {
      _selectedDay = day;
    });
  }

  void _onTimelineDayChanged(CivilDay day) {
    final targetMonthIdx = _indexForMonth(day.year, day.month);
    setState(() {
      _selectedDay = day;
      if (targetMonthIdx != null) {
        _visibleMonthIndex = targetMonthIdx;
      }
    });
    if (targetMonthIdx != null &&
        _monthPageController.hasClients &&
        _monthPageController.page?.round() != targetMonthIdx) {
      _programmaticMonthTarget = targetMonthIdx;
      _monthPageController.jumpToPage(targetMonthIdx);
      _programmaticMonthTarget = null;
    }
  }

  CivilDay _resolveSelectedDayForMonth(DateTime monthDate, CivilDay today) {
    if (_selectedDay.year == monthDate.year &&
        _selectedDay.month == monthDate.month) {
      return _selectedDay;
    }
    if (monthDate.year == today.year && monthDate.month == today.month) {
      return today;
    }
    final daysInMonth = DateTime(monthDate.year, monthDate.month + 1, 0).day;
    final clampedDay = _selectedDay.day.clamp(1, daysInMonth);
    return CivilDay(
      year: monthDate.year,
      month: monthDate.month,
      day: clampedDay,
    );
  }

  void _onMonthPageChanged(int index, CivilDay today) {
    if (_programmaticMonthTarget != null && index != _programmaticMonthTarget) {
      return;
    }
    if (_programmaticMonthTarget == index) {
      _programmaticMonthTarget = null;
    }
    final monthDate = _months[index];
    final nextSelected = _resolveSelectedDayForMonth(monthDate, today);
    setState(() {
      _visibleMonthIndex = index;
      _selectedDay = nextSelected;
    });
  }

  void _goToMonthIndex(int targetIndex, CivilDay today, {bool animate = true}) {
    final clamped = targetIndex.clamp(0, _months.length - 1);
    if (!_monthPageController.hasClients) {
      _onMonthPageChanged(clamped, today);
      return;
    }
    final distance = (clamped - _visibleMonthIndex).abs();
    if (!animate || distance > 1) {
      _programmaticMonthTarget = clamped;
      _monthPageController.jumpToPage(clamped);
      _programmaticMonthTarget = null;
      final monthDate = _months[clamped];
      setState(() {
        _visibleMonthIndex = clamped;
        _selectedDay = _resolveSelectedDayForMonth(monthDate, today);
      });
      return;
    }
    _programmaticMonthTarget = clamped;
    _monthPageController
        .animateToPage(
          clamped,
          duration: const Duration(milliseconds: 240),
          curve: Curves.easeOutCubic,
        )
        .whenComplete(() {
          if (_programmaticMonthTarget == clamped) {
            _programmaticMonthTarget = null;
          }
        });
  }

  void _jumpToToday(CivilDay today) {
    final targetIndex =
        _indexForMonth(today.year, today.month) ?? _currentMonthIndex;
    final distance = (targetIndex - _visibleMonthIndex).abs();
    setState(() {
      _selectedDay = today;
      _visibleMonthIndex = targetIndex;
    });
    if (!_monthPageController.hasClients) return;
    _programmaticMonthTarget = targetIndex;
    if (distance > 1) {
      _monthPageController.jumpToPage(targetIndex);
      _programmaticMonthTarget = null;
    } else {
      _monthPageController
          .animateToPage(
            targetIndex,
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
          )
          .whenComplete(() {
            if (_programmaticMonthTarget == targetIndex) {
              _programmaticMonthTarget = null;
            }
          });
    }
  }

  void _expandTimeline() {
    setState(() {
      _isTimelineExpanded = true;
    });
  }

  void _collapseTimeline() {
    setState(() {
      _isTimelineExpanded = false;
    });
  }

  Map<CivilDay, List<calendar_logic.CalendarDayTask>> _getMonthTaskMap(
    DateTime monthDate,
    List<TaskInstance> instances,
    List<TaskSchedule> schedules, {
    required CivilDay today,
    String? currentUserId,
  }) {
    final cache = ref.read(calendar_logic.calendarMonthTaskCacheProvider);
    return cache.getMonthTaskMap(
      monthDate: monthDate,
      instances: instances,
      schedules: schedules,
      currentUserId: currentUserId,
      today: today,
    );
  }

  @override
  Widget build(BuildContext context) {
    final instancesVal = ref.watch(taskInstancesProvider);
    final schedulesVal = ref.watch(taskSchedulesProvider);
    final settingsVal = ref.watch(userSettingsProvider);

    if (instancesVal.isLoading || schedulesVal.isLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    final instances = instancesVal.value ?? [];
    final schedules = schedulesVal.value ?? [];
    final currentUserId = ref.watch(authStateProvider).value?.uid;
    final userSettings = settingsVal.value;
    final firstDayOfWeek =
        userSettings?.firstDayOfWeek ?? FirstDayOfWeek.sunday;
    final labelsMap = ref.watch(allLabelsMapProvider);

    final today = CivilDay.fromDateTime(AppClock.now);
    final monthCache = ref.read(calendar_logic.calendarMonthTaskCacheProvider);

    final selectedMonthDate = DateTime(_selectedDay.year, _selectedDay.month);
    final selectedMonthMap = _getMonthTaskMap(
      selectedMonthDate,
      instances,
      schedules,
      today: today,
      currentUserId: currentUserId,
    );
    final selectedDayTasks = selectedMonthMap[_selectedDay] ?? const [];
    final selectedMonthPeakHours = CalendarMonthCard.computePeakMonthHours(
      selectedMonthDate,
      selectedMonthMap,
    );

    final dayPane = CalendarDayPane(
      key: _dayPaneKey,
      selectedDay: _selectedDay,
      today: today,
      dayTasks: selectedDayTasks,
      instances: instances,
      schedules: schedules,
      currentUserId: currentUserId,
      labelsMap: labelsMap,
      userSettings: userSettings,
      monthTaskCache: monthCache,
      peakMonthHours: selectedMonthPeakHours,
      mode: _paneMode,
      suppressEmbeddedTimeline: _isTimelineExpanded,
      onModeChanged: (mode) => setState(() => _paneMode = mode),
      onDayChanged: _onTimelineDayChanged,
      onExpandTimeline: _expandTimeline,
    );

    return PopScope(
      canPop: !_isTimelineExpanded,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && _isTimelineExpanded) {
          _collapseTimeline();
        }
      },
      child: Stack(
        children: [
          TickerMode(
            enabled: !_isTimelineExpanded,
            child: Offstage(
              offstage: _isTimelineExpanded,
              child: LayoutBuilder(
                builder: (context, constraints) {
                  final useHorizontalSplit = constraints.maxWidth >= 640.0;
                  final monthPane = KeyedSubtree(
                    key: _monthPaneKey,
                    child: _buildMonthPane(
                      context,
                      instances: instances,
                      schedules: schedules,
                      today: today,
                      currentUserId: currentUserId,
                      firstDayOfWeek: firstDayOfWeek,
                      labelsMap: labelsMap,
                      userSettings: userSettings,
                      isWide: useHorizontalSplit,
                    ),
                  );

                  if (useHorizontalSplit) {
                    final leftWidth = (constraints.maxWidth * 0.42).clamp(
                      280.0,
                      380.0,
                    );
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        SizedBox(
                          width: leftWidth,
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.fromLTRB(10, 8, 10, 16),
                            child: monthPane,
                          ),
                        ),
                        const VerticalDivider(width: 1, thickness: 0.5),
                        Expanded(child: dayPane),
                      ],
                    );
                  }

                  // On compact narrow viewports (e.g. compact phones with
                  // AppBar + NavigationBar, split-screen, or short landscape),
                  // cap the month pane to half the viewport height inside a
                  // scrollable box so the day pane (especially embedded
                  // Timeline at elevated text scales) retains usable space.
                  final bool isShortViewport =
                      constraints.hasBoundedHeight &&
                      constraints.maxHeight < 620.0;
                  final Widget topMonthSection = isShortViewport
                      ? ConstrainedBox(
                          constraints: BoxConstraints(
                            maxHeight: constraints.maxHeight * 0.5,
                          ),
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
                            child: monthPane,
                          ),
                        )
                      : Padding(
                          padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
                          child: monthPane,
                        );

                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      topMonthSection,
                      const Divider(height: 1, thickness: 0.5),
                      Expanded(child: dayPane),
                    ],
                  );
                },
              ),
            ),
          ),
          if (_isTimelineExpanded)
            CalendarDayTimelineView(
              initialDay: _selectedDay,
              onBackToMonth: _collapseTimeline,
              onDayChanged: _onTimelineDayChanged,
              instances: instances,
              schedules: schedules,
              currentUserId: currentUserId,
              today: today,
              userSettings: userSettings,
              monthTaskCache: monthCache,
            ),
        ],
      ),
    );
  }

  Widget _buildMonthPane(
    BuildContext context, {
    required List<TaskInstance> instances,
    required List<TaskSchedule> schedules,
    required CivilDay today,
    required String? currentUserId,
    required FirstDayOfWeek firstDayOfWeek,
    required Map<String, TaskLabel> labelsMap,
    required UserSettings? userSettings,
    required bool isWide,
  }) {
    final theme = Theme.of(context);
    final locale = Localizations.localeOf(context).toString();
    final activeMonth = _months[_visibleMonthIndex];
    final monthTitle = formatCalendarMonthYear(locale, activeMonth);
    final isCurrentMonth =
        activeMonth.year == today.year && activeMonth.month == today.month;
    final effectiveMonthIndex = _programmaticMonthTarget ?? _visibleMonthIndex;

    final cellHeight = isWide
        ? CalendarMonthCard.wideCellHeight
        : CalendarMonthCard.narrowCellHeight;
    // Reserve full 6-row height so swiping between 5-week and 6-week months
    // never clips the bottom week mid-drag or shifts the day pane below.
    final gridHeight = 40.0 + (_maxCalendarRows * cellHeight);

    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.2,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Month Navigation Header
          Row(
            children: [
              IconButton(
                key: const Key('calendar_previous_month_button'),
                icon: const Icon(Icons.chevron_left, size: 22),
                visualDensity: VisualDensity.compact,
                tooltip: context.l10n.calendarPreviousMonth,
                onPressed: effectiveMonthIndex > 0
                    ? () => _goToMonthIndex(
                        (_programmaticMonthTarget ?? _visibleMonthIndex) - 1,
                        today,
                      )
                    : null,
              ),
              Expanded(
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Flexible(
                      child: Text(
                        monthTitle,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.bold,
                          color: isCurrentMonth
                              ? theme.colorScheme.primary
                              : null,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              IconButton(
                key: const Key('calendar_next_month_button'),
                icon: const Icon(Icons.chevron_right, size: 22),
                visualDensity: VisualDensity.compact,
                tooltip: context.l10n.calendarNextMonth,
                onPressed: effectiveMonthIndex < _months.length - 1
                    ? () => _goToMonthIndex(
                        (_programmaticMonthTarget ?? _visibleMonthIndex) + 1,
                        today,
                      )
                    : null,
              ),
              TextButton(
                key: const Key('calendar_jump_to_today_button'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  minimumSize: const Size(0, 32),
                ),
                onPressed: () => _jumpToToday(today),
                child: Text(context.l10n.calendarJumpToToday),
              ),
            ],
          ),
          // Swipeable Month Grid
          SizedBox(
            height: gridHeight,
            child: PageView.builder(
              key: const Key('calendar_month_pager'),
              controller: _monthPageController,
              itemCount: _months.length,
              onPageChanged: (index) => _onMonthPageChanged(index, today),
              itemBuilder: (context, index) {
                final monthDate = _months[index];
                return SingleChildScrollView(
                  physics: const NeverScrollableScrollPhysics(),
                  child: CalendarMonthCard(
                    monthDate: monthDate,
                    dayTaskMap: _getMonthTaskMap(
                      monthDate,
                      instances,
                      schedules,
                      today: today,
                      currentUserId: currentUserId,
                    ),
                    today: today,
                    selectedDay: _selectedDay,
                    isWide: isWide,
                    showMonthHeader: false,
                    firstDayOfWeek: firstDayOfWeek,
                    labelsMap: labelsMap,
                    userSettings: userSettings,
                    onDayTap: _selectDay,
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
