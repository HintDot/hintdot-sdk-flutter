import 'dart:io';

import 'session_tracker.dart';

/// The file the native freeze watch writes once the app has not answered for [HangMark.after], and deletes when it answers
/// again: found at the next launch, the app was closed while frozen. One line, the process id and the freeze's start in
/// epoch milliseconds.
final class HangMark {
  /// The mark in the SDK's folder [directory].
  HangMark(String directory) : path = '$directory${Platform.pathSeparator}hang';

  /// How long without an answer counts as frozen: Android's own limit for an input event.
  static const after = Duration(seconds: 5);

  /// The file.
  final String path;

  /// When the run [session] was left open in froze, UTC. Null without a mark, or with one of another run.
  /// Never throws.
  DateTime? stalledSince(SessionSnapshot session) {
    try {
      final parts = File(path).readAsStringSync().trim().split(' ');
      final since = parts.length == 2 ? int.tryParse(parts[1]) : null;
      if (since == null || session.processId == 0 || int.tryParse(parts[0]) != session.processId) {
        return null;
      }
      final at = DateTime.fromMillisecondsSinceEpoch(since, isUtc: true);
      return at.isBefore(session.startedAt) ? null : at;
    } on FileSystemException {
      return null;
    }
  }

  /// Deletes the mark, if any. Never throws.
  void clear() {
    try {
      final file = File(path);
      if (file.existsSync()) {
        file.deleteSync();
      }
    } on FileSystemException {
      /* Its process id no longer matches a session: harmless. */
    }
  }
}
