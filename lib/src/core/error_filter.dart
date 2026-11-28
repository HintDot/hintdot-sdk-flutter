import 'error_key.dart';
import 'stack_frame.dart';

/// Lets an error through once per session, and at most [maxPerSession] distinct errors per
/// session: a throwing `build()` would otherwise report every frame (Aptabase's rule). Errors are
/// told apart by type and [ErrorKey], the key the server groups by.
final class ErrorFilter {
  /// Distinct errors reported per session.
  static const maxPerSession = 50;

  final Set<String> _seen = {};

  /// True the first time this type and first in-app frame (or, without one, this type and masked
  /// message) occur in the session, while under the cap.
  bool admit(String type, String message, List<StackFrame> frames) {
    if (_seen.length >= maxPerSession) {
      return false;
    }
    final frame = ErrorKey.frame(frames);
    final key = frame.isNotEmpty ? '$type\nframe\n$frame' : '$type\nmessage\n${ErrorKey.message(message)}';
    return _seen.add(key);
  }

  /// Starts counting afresh: a new session began.
  void reset() => _seen.clear();
}
