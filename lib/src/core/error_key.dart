import 'event_rules.dart';
import 'stack_frame.dart';

/// What an error is grouped by, the server's grouping rule:
/// the function of the first in-app frame, or without one the message with quoted text, hex ids
/// and numbers masked. Used to dedup on the device. A change here is a change in the server and in
/// every other SDK.
abstract final class ErrorKey {
  /// The masked message is cut to this many characters.
  static const maxMessage = 200;

  static final _quoted = RegExp('\'[^\']*\'|"[^"]*"');
  static final _hexId = RegExp('0x[0-9a-fA-F]+'
      '|[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
      '|[0-9a-fA-F]{16,}');
  static final _number = RegExp(r'[0-9]+(\.[0-9]+)?');

  /// The function of the first in-app frame, trimmed. Empty when no frame is in-app.
  static String frame(List<StackFrame> frames) {
    for (final frame in frames) {
      final function = frame.function.trim();
      if (frame.inApp && function.isNotEmpty) {
        return function;
      }
    }
    return '';
  }

  /// [message] with quoted text masked as `'*'`, then hex ids as `*`, then numbers as `#`, cut to
  /// [maxMessage].
  static String message(String message) {
    var masked = message.replaceAll(_quoted, "'*'");
    masked = masked.replaceAll(_hexId, '*');
    masked = masked.replaceAll(_number, '#');
    return EventRules.cut(masked, maxMessage);
  }
}
