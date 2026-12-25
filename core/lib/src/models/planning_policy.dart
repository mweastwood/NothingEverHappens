/// Controls how [DayPlanSolver] handles a task when a day does not have enough
/// open unblocked capacity to fit it.
enum OverbookPolicy {
  /// Never auto-punt or auto-skip. If it cannot fit in standard open slots,
  /// the solver may propose borrowing from soft-protected blocks (e.g. Fun) or
  /// flag an overbooked conflict for user/partner resolution.
  mustDo,

  /// Propose deferring the task instance to the earliest upcoming day with
  /// available capacity (before any hard deadline, or within the lookahead window).
  punt,

  /// Propose skipping the task instance (`scheduler_capacity_limit`) so daily
  /// or weekly routines shed load cleanly without piling up.
  skip;

  String toJson() => name;

  static OverbookPolicy? tryParse(String? value) {
    switch (value?.toLowerCase()) {
      case 'mustdo':
      case 'must_do':
        return OverbookPolicy.mustDo;
      case 'punt':
        return OverbookPolicy.punt;
      case 'skip':
        return OverbookPolicy.skip;
      default:
        return null;
    }
  }
}

/// Controls whether a task is anchored to a fixed appointment time or can float
/// anywhere within its `[startRelativeTime, dueRelativeTime]` availability window.
enum TimeFlexibility {
  /// Fixed appointment (e.g. doctor visit 2:00 PM – 3:00 PM) that anchors first.
  pinned,

  /// Flexible task that [DayPlanSolver] can place in any open slot within its
  /// availability window while respecting protected time blocks.
  windowed;

  String toJson() => name;

  static TimeFlexibility? tryParse(String? value) {
    switch (value?.toLowerCase()) {
      case 'pinned':
        return TimeFlexibility.pinned;
      case 'windowed':
        return TimeFlexibility.windowed;
      default:
        return null;
    }
  }
}
