/// One frame of an error's stack, as sent in the event's `frames`: the format every SDK sends,
/// whatever its language.
final class StackFrame {
  /// A frame of [function].
  const StackFrame({
    required this.function,
    this.module,
    this.file,
    this.line,
    this.column,
    required this.inApp,
  });

  /// The function as Dart names it, qualified by its class: `HomePage.build`.
  final String function;

  /// The library it lives in: `package:my_app/home.dart`, `dart:core`. Null when unknown.
  final String? module;

  /// The source file's name without its folder. Null when unknown.
  final String? file;

  /// The line, from 1. Null when unknown.
  final int? line;

  /// The column, from 1. Null when unknown.
  final int? column;

  /// True for the app's own code, false for Dart's, Flutter's and this SDK's.
  final bool inApp;

  /// The frame as the JSON object the server reads.
  Map<String, Object?> toJson() => {
        'function': function,
        if (module != null) 'module': module,
        if (file != null) 'file': file,
        if (line != null) 'line': line,
        if (column != null) 'column': column,
        'in_app': inApp,
      };
}
