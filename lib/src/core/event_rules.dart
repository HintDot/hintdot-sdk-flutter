import 'dart:convert';

/// The server's rules for event names, properties and fields, checked before an
/// event is queued: a typo shows as a warning in the console instead of an event the server
/// silently rejects.
abstract final class EventRules {
  /// At most this many custom properties per event.
  static const maxProps = 30;

  /// Property values are stored as text of at most this many characters. Longer ones are cut.
  static const maxValueLength = 256;

  /// An error's stack is stored as text of at most this many characters.
  static const maxStackLength = 16384;

  /// The longest screen name the server accepts.
  static const maxScreenName = 128;

  /// The longest build number the server accepts.
  static const maxAppBuild = 64;

  /// The longest version the server accepts.
  static const maxAppVersion = 64;

  static final _name = RegExp(r'^[A-Za-z0-9_.:\-]{1,64}$');

  /// Checks an event. On success [EventCheck.props] holds the properties as the queue stores them:
  /// strings, integers, finite doubles, booleans and null kept, text cut to [maxValueLength], any
  /// other value written as JSON text. On failure [EventCheck.problem] is a sentence for the
  /// developer.
  static EventCheck check(String name, Map<String, Object?>? props) {
    if (!_name.hasMatch(name)) {
      return EventCheck.problem(
          "Event name '$name' is invalid: use 1 to 64 letters, digits, '_', '.', ':' or '-'.");
    }
    final clean = <String, Object?>{};
    if (props != null) {
      if (props.length > maxProps) {
        return EventCheck.problem(
            "Event '$name' has ${props.length} properties: at most $maxProps are accepted.");
      }
      for (final entry in props.entries) {
        if (!_name.hasMatch(entry.key)) {
          return EventCheck.problem("Event '$name' has an invalid property key '${entry.key}': "
              "use 1 to 64 letters, digits, '_', '.', ':' or '-'.");
        }
        clean[entry.key] = _value(entry.value);
      }
    }
    return EventCheck.ok(clean);
  }

  /// [text] cut to [max] UTF-16 units, as the server counts.
  static String cut(String text, int max) => text.length <= max ? text : text.substring(0, max);

  static Object? _value(Object? value) {
    if (value == null || value is bool || value is int) {
      return value;
    }
    if (value is double) {
      return value.isFinite ? value : null;
    }
    if (value is String) {
      return cut(value, maxValueLength);
    }
    if (value is Enum) {
      return cut(value.name, maxValueLength);
    }
    try {
      return cut(jsonEncode(value), maxValueLength);
    } on Object {
      return cut(value.toString(), maxValueLength);
    }
  }
}

/// The result of [EventRules.check].
final class EventCheck {
  /// A passed check with the cleaned properties.
  const EventCheck.ok(Map<String, Object?> this.props) : problem = null;

  /// A failed check.
  const EventCheck.problem(String this.problem) : props = null;

  /// The cleaned properties. Null when the check failed.
  final Map<String, Object?>? props;

  /// Why the server would reject the event. Null when it passed.
  final String? problem;
}
