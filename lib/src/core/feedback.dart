import 'dart:collection';

import 'event_rules.dart';

/// A message's category: a bug report, an idea for the app, or any other message.
enum HintDotFeedbackCategory {
  /// A bug report.
  bug,

  /// An idea for the app: a feature, a change, an improvement.
  idea,

  /// Any other message.
  other,
}

/// The server's rules for a user's message (`HintDotClient.sendFeedback`), checked before it is sent, so a mistake
/// shows as a warning in the console.
abstract final class FeedbackRules {
  /// The name of the event a message is sent as.
  static const eventName = 'feedback';

  /// The property a message's category is sent in.
  static const categoryProp = 'category';

  /// A message's text is kept to at most this many characters. A longer one is cut.
  static const maxTextLength = 4096;

  /// The most messages one running app sends in any minute. More are dropped.
  static const maxPerMinute = 5;

  /// The text as it is sent: cut to [maxTextLength], never inside a surrogate pair. Null when it is empty or only
  /// white space, which is not sent. [FeedbackText.cut] is true when it was longer.
  static FeedbackText? text(String text) {
    if (text.trim().isEmpty) {
      return null;
    }
    if (text.length <= maxTextLength) {
      return FeedbackText(text, cut: false);
    }
    var end = maxTextLength;
    if (_isHighSurrogate(text.codeUnitAt(end - 1))) {
      end--;
    }
    return FeedbackText(text.substring(0, end), cut: true);
  }

  /// The properties a message is sent with: the app's own, checked by [EventRules], and the category. A
  /// [categoryProp] among the app's is replaced by the category given, or removed when none is. Properties that break
  /// the rules are left out with a [FeedbackProps.problem] for the developer, so the text still goes.
  static FeedbackProps props(HintDotFeedbackCategory? category, Map<String, Object?>? props) {
    var clean = <String, Object?>{};
    String? problem;
    if (props != null && props.isNotEmpty) {
      final own = {
        for (final entry in props.entries)
          if (entry.key != categoryProp) entry.key: entry.value,
      };
      final room = EventRules.maxProps - (category == null ? 0 : 1);
      final check = EventRules.check(eventName, own);
      if (own.length > room) {
        problem = 'A feedback message has ${own.length} properties: at most $room are accepted beside its category. '
            'It is sent without them.';
      } else if (check.props == null) {
        problem = '${check.problem} The feedback message is sent without its properties.';
      } else {
        clean = check.props!;
      }
    }
    if (category != null) {
      clean[categoryProp] = category.name;
    }
    return FeedbackProps(clean, problem);
  }

  /// Whether a message at [now] keeps within [maxPerMinute] of the times in [sent], which it then joins. A clock set
  /// back forgets the times after it.
  static bool admit(Queue<DateTime> sent, DateTime now) {
    while (sent.isNotEmpty && (now.difference(sent.first) >= const Duration(minutes: 1) || now.isBefore(sent.first))) {
      sent.removeFirst();
    }
    if (sent.length >= maxPerMinute) {
      return false;
    }
    sent.addLast(now);
    return true;
  }

  /*
   * A URL or an absolute path, as the C# core reads one, each only where a word starts (group 1 is what comes before
   * it), so a relative "assets/a/b" or a date stays. A URL (group 2, a scheme of two letters or more and "://") is
   * taken up to a space here, and [_urlEnd] finds where it really ends. A path (group 3) is a Windows drive or UNC
   * share, or any POSIX path of two parts or more, wherever it is mounted: a list of home folders always misses one
   * (/media/name, /run/media/name). A folder may hold spaces as long as it does not end with one, so "a.txt to /b/c"
   * is two paths. A Windows folder holds no ":", which Windows forbids, so "a.txt to D:\b" is two paths too. A POSIX
   * folder may hold one and its separator is "/" only. The last part ends at a space, quote or bracket, and keeps a
   * ":123" line number.
   */
  static final _absolutePath = RegExp(
      r'''(^|[^A-Za-z0-9_.~/\\-])(?:([A-Za-z][A-Za-z0-9+.-]+://[^\s<>]*)|((?:[A-Za-z]:[\\/]|\\\\)(?:(?:[^\\/\r\n:'"\[\]()]*[^\s\\/:'"\[\]()])?[\\/])*[^\s\\/'"\[\]()]*|/[^\s\\/'"\[\]()]+/(?:(?:[^/\r\n'"\[\]()]*[^\s/'"\[\]()])?/)*[^\s\\/'"\[\]()]*))''');

  static final _query = RegExp(r'[?#].*$');

  /* A query that holds one of these after a bracket goes on past it. */
  static final _queryGoesOn = RegExp('[=&]');

  /// [text] with every absolute path cut to its last part (`/data/user/0/com.app/files/save.dat` and
  /// `/media/name/Game/save.dat` become `save.dat`), a `file://` URL too, and every other URL without its query and
  /// fragment, which may hold a token.
  static String scrubPaths(String text) => text.replaceAllMapped(_absolutePath, (match) {
        final before = match[1]!;
        final url = match[2];
        if (url == null) {
          return before + _fileName(match[3]!);
        }
        final end = _urlEnd(url, before);
        final address = url.substring(0, end).replaceFirst(_query, '');
        /* What follows the URL is text again, and may hold a path. */
        return before +
            (address.toLowerCase().startsWith('file:') ? _fileName(address) : address) +
            scrubPaths(url.substring(end));
      });

  /*
   * Where a URL ends: at a closing bracket it did not open, so "url(...)" and "(see ...)" keep theirs, at a quote in its
   * address, or in its query at the quote it was opened with ([before]). Brackets inside it ("[::1]", "filter[]") and
   * other quotes in its query belong to it, so a token after them goes with the query. In the query an unopened
   * bracket ends it only when no "=" or "&" follows ("?filter=)&token=..." goes on): a wrong guess drops text, never a
   * token.
   */
  static int _urlEnd(String url, String before) {
    var depth = 0;
    var query = false;
    for (var i = 0; i < url.length; i++) {
      final c = url[i];
      if (c == '?' || c == '#') {
        query = true;
      } else if (c == '(' || c == '[') {
        depth++;
      } else if (c == ')' || c == ']') {
        if (depth > 0) {
          depth--;
        } else if (!query || !url.substring(i).contains(_queryGoesOn)) {
          return i;
        }
      } else if ((c == "'" || c == '"') && (!query || c == before)) {
        return i;
      }
    }
    return url.length;
  }

  static String _fileName(String path) {
    var trimmed = path;
    while (trimmed.endsWith('/') || trimmed.endsWith(r'\')) {
      trimmed = trimmed.substring(0, trimmed.length - 1);
    }
    final slash = trimmed.lastIndexOf('/') > trimmed.lastIndexOf(r'\') ? trimmed.lastIndexOf('/') : trimmed.lastIndexOf(r'\');
    return slash < 0 ? trimmed : trimmed.substring(slash + 1);
  }

  static bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;
}

/// A message's text as [FeedbackRules.text] keeps it.
final class FeedbackText {
  /// A text, [cut] when it was longer than [FeedbackRules.maxTextLength].
  const FeedbackText(this.text, {required this.cut});

  /// The text to send.
  final String text;

  /// True when the text was cut.
  final bool cut;
}

/// A message's properties as [FeedbackRules.props] makes them.
final class FeedbackProps {
  /// The properties and, when the app's were left out, why.
  const FeedbackProps(this.props, this.problem);

  /// The properties to send, with the category.
  final Map<String, Object?> props;

  /// A sentence for the developer when the app's properties were left out. Null otherwise.
  final String? problem;
}

/// The app's last log lines, kept in memory for a message that attaches them. Never written to disk or sent
/// otherwise. Every absolute path is cut to its file name as the line comes in.
final class LogTail {
  /// The kept lines, at most this many characters together with their line breaks.
  static const maxLength = 4096;

  final Queue<String> _lines = Queue();
  int _length = 0;

  /// Keeps one line, dropping the oldest past [maxLength]. A longer line keeps its end. An empty one is ignored.
  void add(String line) {
    var kept = FeedbackRules.scrubPaths(line.trimRight());
    if (kept.isEmpty) {
      return;
    }
    if (kept.length > maxLength) {
      kept = kept.substring(kept.length - maxLength);
      final first = kept.codeUnitAt(0);
      if (first >= 0xDC00 && first <= 0xDFFF) {
        kept = kept.substring(1);
      }
    }
    _lines.addLast(kept);
    _length += kept.length + 1;
    /* The last line's break is not sent, hence the 1 off. */
    while (_length - 1 > maxLength && _lines.length > 1) {
      _length -= _lines.removeFirst().length + 1;
    }
  }

  /// The kept lines, oldest first, one per line. Empty when none are kept.
  String get text => _lines.join('\n');

  /// Forgets every kept line.
  void clear() {
    _lines.clear();
    _length = 0;
  }
}
