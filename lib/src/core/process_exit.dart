import 'session_tracker.dart';

/// Why the system says an earlier run of the app ended, as Android 11 and later keeps it
/// (`android.app.ApplicationExitInfo`). No other system tells it.
final class ProcessExit {
  /// A record. See the fields.
  const ProcessExit({required this.processId, required this.at, required this.reason, required this.importance});

  /// The run's process id. The system gives it to another process later.
  final int processId;

  /// When the run ended, device time UTC.
  final DateTime at;

  /// Android's reason, a `REASON_` constant of `ApplicationExitInfo`.
  final int reason;

  /// How much the run mattered to the user as it ended, an `IMPORTANCE_` constant of
  /// `ActivityManager.RunningAppProcessInfo`.
  final int importance;

  /// The newest record of the run [session] was used in: its process id, and a time not before the session's start,
  /// since the system gives an id again. Null when there is none or the session's process id is not known.
  static ProcessExit? find(List<ProcessExit> exits, SessionSnapshot session) {
    ProcessExit? newest;
    for (final exit in exits) {
      if (session.processId != 0 &&
          exit.processId == session.processId &&
          !exit.at.isBefore(session.startedAt) &&
          (newest == null || exit.at.isAfter(newest.at))) {
        newest = exit;
      }
    }
    return newest;
  }
}

/// Why a session the app never closed ended, as `session_end` says it: from the system's record of the run and
/// the freeze watch's mark, in that order of trust. The same rule as the Unity SDK's `ExitCause`.
final class ExitCause {
  const ExitCause._(this.cause, {this.anr = false, this.foreground});

  /// The cause of the end of a session with the system's record [exit], if any. [stalled]: the app was frozen.
  factory ExitCause.of(ProcessExit? exit, {required bool stalled}) {
    final foreground =
        exit == null ? null : exit.importance == _importanceForeground || exit.importance == _importanceVisible;
    return switch (exit?.reason) {
      _reasonCrash || _reasonNativeCrash => ExitCause._('crash', foreground: foreground),
      _reasonAnr => ExitCause._('hang', anr: true, foreground: foreground),
      _reasonLowMemory => ExitCause._('memory', foreground: foreground),
      /* Closed by the user or the system while frozen: the freeze is why. */
      _ when stalled => ExitCause._('hang', foreground: foreground),
      _reasonUserRequested || _reasonUserStopped => ExitCause._('user', foreground: foreground),
      _ => ExitCause._('unknown', foreground: foreground),
    };
  }

  /* ApplicationExitInfo's reasons. */
  static const _reasonLowMemory = 3;
  static const _reasonCrash = 4;
  static const _reasonNativeCrash = 5;
  static const _reasonAnr = 6;
  static const _reasonUserRequested = 10;
  static const _reasonUserStopped = 11;

  /* RunningAppProcessInfo's importances of an app the user sees. */
  static const _importanceForeground = 100;
  static const _importanceVisible = 200;

  /// `crash`, `hang`, `memory`, `user` or `unknown`.
  final String cause;

  /// True when Android closed the app as not responding.
  final bool anr;

  /// Whether the user saw the app as it ended. Null without a record.
  final bool? foreground;
}
