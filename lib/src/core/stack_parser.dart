import 'event_rules.dart';
import 'stack_frame.dart';

/// Reads a Dart VM stack trace into [StackFrame]s, crash site first, by the rules Sentry's and
/// PostHog's Dart SDKs use:
///
/// * a frame is not in-app when its library is `dart:…`, `package:flutter/…` or this SDK's own,
///   or its package is listed in `inAppExcludes`. A package in `inAppIncludes` is in-app. Any other
///   frame is in-app.
/// * a `dart:` or `package:` library is sent whole as the module. A `file:` path is never sent,
///   only its file name, because it may hold the developer's user name.
/// * `<asynchronous suspension>` and the address-only lines of an obfuscated build
///   (`--split-debug-info`) are left out: such a stack has no function to group by.
///
/// Stateless.
final class StackParser {
  /// A parser with the developer's corrections of what counts as the app's code.
  StackParser({Set<String> inAppIncludes = const {}, Set<String> inAppExcludes = const {}})
      : _includes = inAppIncludes,
        _excludes = inAppExcludes;

  /// Frames read from one stack. The rest of a deeper one is left out.
  static const maxFrames = 128;

  /// This SDK's own package: its frames are never the app's.
  static const sdkPackage = 'hintdot_flutter';

  final Set<String> _includes;
  final Set<String> _excludes;

  static final _frame = RegExp(r'^#[0-9]+\s+(.+?)\s+\((.+)\)\s*$');
  static final _lineAndColumn = RegExp(r'^(.*):([0-9]+):([0-9]+)$');
  static final _lineOnly = RegExp(r'^(.*):([0-9]+)$');

  /// The frames of [stack], at most [maxFrames]. Empty when it has none.
  List<StackFrame> parse(String stack) {
    final frames = <StackFrame>[];
    for (final line in stack.split(RegExp(r'\r\n|\r|\n'))) {
      final frame = _parseLine(line.trim());
      if (frame == null) {
        continue;
      }
      frames.add(frame);
      if (frames.length >= maxFrames) {
        break;
      }
    }
    return frames;
  }

  StackFrame? _parseLine(String line) {
    final match = _frame.firstMatch(line);
    if (match == null) {
      return null;
    }
    final function = match.group(1)!.trim();
    var location = match.group(2)!.trim();
    int? lineNo;
    int? column;
    final both = _lineAndColumn.firstMatch(location);
    final one = both == null ? _lineOnly.firstMatch(location) : null;
    if (both != null) {
      location = both.group(1)!;
      lineNo = int.tryParse(both.group(2)!);
      column = int.tryParse(both.group(3)!);
    } else if (one != null) {
      location = one.group(1)!;
      lineNo = int.tryParse(one.group(2)!);
    }
    final library = location.startsWith('dart:') || location.startsWith('package:');
    final slash = location.lastIndexOf('/');
    final file = slash < 0 ? location : location.substring(slash + 1);
    return StackFrame(
      function: EventRules.cut(function, EventRules.maxValueLength),
      module: library ? EventRules.cut(location, EventRules.maxValueLength) : null,
      file: file.isEmpty ? null : EventRules.cut(file, EventRules.maxValueLength),
      line: lineNo != null && lineNo > 0 ? lineNo : null,
      column: column != null && column > 0 ? column : null,
      inApp: _inApp(location),
    );
  }

  bool _inApp(String location) {
    if (location.startsWith('dart:')) {
      return false;
    }
    if (location.startsWith('package:')) {
      final end = location.indexOf('/');
      final package = location.substring('package:'.length, end < 0 ? location.length : end);
      if (_includes.contains(package)) {
        return true;
      }
      if (_excludes.contains(package) || package == 'flutter' || package == sdkPackage) {
        return false;
      }
    }
    return true;
  }
}
