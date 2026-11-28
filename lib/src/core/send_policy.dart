import 'dart:math';

import 'host.dart';

/// What to do with a batch after a send attempt.
enum SendAction {
  /// Stored or a known repeat: delete the file, send the next one.
  delete,

  /// Rejected for good: delete the file without retrying, and say why.
  drop,

  /// Too large: split the file in two and send the halves.
  split,

  /// The key is unknown or was replaced: keep the queue, send nothing until the next launch.
  stop,

  /// Not received: keep the file and try it again after [SendDecision.delay].
  retry,
}

/// A [SendAction] and, for [SendAction.retry], how long to wait.
final class SendDecision {
  /// A decision to [action], waiting [delay] first.
  const SendDecision(this.action, [this.delay = Duration.zero]);

  /// What to do.
  final SendAction action;

  /// The wait before the next attempt. Zero for every action but [SendAction.retry].
  final Duration delay;
}

/// The answer to a send attempt, by status code, as the Unity SDK's `SendPolicy`: 2xx delete.
/// 401 stop. 413 split. 0, 408, 429 and 5xx retry. Any other status drop.
abstract final class SendPolicy {
  /// The wait after the first failure.
  static const firstBackoff = Duration(seconds: 30);

  /// The longest wait between attempts.
  static const maxBackoff = Duration(minutes: 15);

  /// Decides by [result]. [failures] counts the failed attempts in a row, this one included.
  static SendDecision decide(HttpResult result, int failures, Random random) {
    final status = result.status;
    if (status >= 200 && status < 300) {
      return const SendDecision(SendAction.delete);
    }
    if (status == 401) {
      return const SendDecision(SendAction.stop);
    }
    if (status == 413) {
      return const SendDecision(SendAction.split);
    }
    if (status == 0 || status == 408 || status == 429 || status >= 500) {
      var delay = backoff(failures, random);
      final retryAfter = result.retryAfter;
      if (retryAfter != null && retryAfter > delay) {
        delay = retryAfter;
      }
      return SendDecision(SendAction.retry, delay);
    }
    return const SendDecision(SendAction.drop);
  }

  /// 30 s after the first failure, doubling to at most 15 minutes, then spread by ±20 % so that
  /// devices that lost the connection together do not come back together. Never above the cap.
  static Duration backoff(int failures, Random random) {
    final steps = max(0, min(failures, 20) - 1);
    var seconds = min(firstBackoff.inSeconds * pow(2, steps).toDouble(), maxBackoff.inSeconds.toDouble());
    seconds *= 0.8 + 0.4 * random.nextDouble();
    return Duration(milliseconds: (min(seconds, maxBackoff.inSeconds.toDouble()) * 1000).round());
  }
}
