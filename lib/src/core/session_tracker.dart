/// A session as last saved: what recovery needs when the app was killed.
final class SessionSnapshot {
  /// A snapshot. See the fields.
  SessionSnapshot({
    required this.id,
    required this.startedAt,
    required this.lastActivity,
    this.engagedMs = 0,
    this.nextSeq = 0,
    this.processId = 0,
  });

  /// The session id (UUID v7).
  final String id;

  /// When it started, device time UTC.
  final DateTime startedAt;

  /// The last moment the app was in the foreground, device time UTC.
  DateTime lastActivity;

  /// Milliseconds the app was in the foreground so far.
  int engagedMs;

  /// The `seq` of the session's next event.
  int nextSeq;

  /// The process the session was last saved in, to find why it ended. 0 when not known.
  int processId;

  /// A copy, so a stored snapshot does not change with the open session.
  SessionSnapshot copy() => SessionSnapshot(
      id: id, startedAt: startedAt, lastActivity: lastActivity, engagedMs: engagedMs, nextSeq: nextSeq,
      processId: processId);
}

/// The timing of one session on a phone: foreground time, the 30-minute timeout in the background
/// and the numbering of events (the Unity SDK's `SessionTracker` with one state, `active`, for its
/// focus and pause). Knows nothing of events or files.
///
/// The app is active while it is resumed. Only active time counts as engaged time. A gap of
/// [timeout] or more between two calls while active (the process was frozen) counts as inactivity
/// from the last call.
final class SessionTracker {
  /// Inactive this long, the session is over (PostHog's and Firebase's default).
  static const timeout = Duration(minutes: 30);

  bool _active = true;
  DateTime _mark = DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  /* Engaged microseconds short of a whole millisecond, carried to the next call. */
  int _engagedRemainder = 0;
  DateTime? _inactiveSince;
  SessionSnapshot? _current;

  /// The open session as it stands, a copy. Null when none is open.
  SessionSnapshot? get current => _current?.copy();

  /// True while the app is in the foreground.
  bool get active => _active;

  /// The open session's engaged milliseconds up to the last call. 0 when none is open.
  int get engagedMs => _current?.engagedMs ?? 0;

  /// Opens a session at [now]. The previous one, if any, is forgotten.
  void begin(String id, DateTime now) {
    _current = SessionSnapshot(id: id, startedAt: now, lastActivity: now);
    _mark = now;
    _engagedRemainder = 0;
    _inactiveSince = _active ? null : now;
  }

  /// The `seq` for the next event of the open session. Throws [StateError] when none is open.
  int nextSeq() {
    final current = _current;
    if (current == null) {
      throw StateError('No session is open.');
    }
    return current.nextSeq++;
  }

  /// Counts the time up to [now]. Returns the moment the open session went inactive when it has
  /// been inactive for [timeout] by now, else null.
  DateTime? advance(DateTime now) {
    final current = _current;
    if (current == null) {
      _mark = now;
      return null;
    }
    if (_active) {
      final gap = now.difference(_mark);
      if (gap >= timeout) {
        /* Frozen, not used: the session went quiet at the last call. */
        _inactiveSince = _mark;
        _mark = now;
        return _inactiveSince;
      }
      if (gap > Duration.zero) {
        final micros = _engagedRemainder + gap.inMicroseconds;
        current.engagedMs += micros ~/ Duration.microsecondsPerMillisecond;
        _engagedRemainder = micros % Duration.microsecondsPerMillisecond;
      }
      current.lastActivity = now;
    }
    _mark = now;
    final since = _inactiveSince;
    if (!_active && since != null && now.difference(since) >= timeout) {
      return since;
    }
    return null;
  }

  /// Applies a foreground change at [now]. Returns as [advance] does, for the time before it.
  DateTime? setActive(bool active, DateTime now) {
    final timedOut = advance(now);
    _active = active;
    if (_active) {
      _inactiveSince = null;
      _current?.lastActivity = now;
    } else {
      _inactiveSince ??= now;
    }
    return timedOut;
  }

  /// Closes the open session and returns its final numbers. Null when none was open.
  SessionSnapshot? end() {
    final ended = _current;
    _current = null;
    _inactiveSince = null;
    return ended;
  }
}
