import 'error_key.dart';
import 'stack_frame.dart';

/// Lets an error through once per session, and at most [maxPerSession] distinct errors per
/// session: a throwing `build()` would otherwise report every frame (Aptabase's rule). Errors are
/// told apart by type and [ErrorKey], the key the server groups by. What it holds back it counts, so the
/// server learns how often each error came ([takeRepeats]).
final class ErrorFilter {
  /// Distinct errors reported per session.
  static const maxPerSession = 50;

  final Map<String, ReportedError> _seen = {};

  /* The errors that came again since takeRepeats was last called. */
  final Set<ReportedError> _repeated = {};

  /// The error to send, the first time this type and first in-app frame (or, without one, this type and
  /// masked message) occur in the session, while under the cap: the caller sets its [ReportedError.eventId].
  /// Null for one that is not sent: a repeat, counted also past the cap, or a new error over it.
  ReportedError? admit(String type, String message, List<StackFrame> frames, DateTime now) {
    final frame = ErrorKey.frame(frames);
    final key = frame.isNotEmpty ? '$type\nframe\n$frame' : '$type\nmessage\n${ErrorKey.message(message)}';
    final known = _seen[key];
    if (known != null) {
      known
        ..repeats += 1
        ..lastAt = now;
      _repeated.add(known);
      return null;
    }
    if (_seen.length >= maxPerSession) {
      return null;
    }
    return _seen[key] = ReportedError(now);
  }

  /// The errors that came again since the last call, each with its count of the whole session.
  List<ReportedError> takeRepeats() {
    final taken = _repeated.toList();
    _repeated.clear();
    return taken;
  }

  /// Starts counting afresh: a new session began.
  void reset() {
    _seen.clear();
    _repeated.clear();
  }
}

/// An error the session sent, and how often it came again.
final class ReportedError {
  /// An error that came for the first time at [lastAt].
  ReportedError(this.lastAt);

  /// The `event_id` it was sent under. Empty until it was.
  String eventId = '';

  /// How many times it came after the first, in the session so far.
  int repeats = 0;

  /// When it last came, device time UTC.
  DateTime lastAt;
}
