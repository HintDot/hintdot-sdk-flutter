import 'dart:math';

/// The device clock. All times are UTC.
abstract interface class HintDotClock {
  /// The current device time, UTC.
  DateTime get utcNow;
}

/// The real clock.
final class SystemClock implements HintDotClock {
  /// The real clock.
  const SystemClock();

  @override
  DateTime get utcNow => DateTime.now().toUtc();
}

/// Where the SDK's warnings go. Never throws.
abstract interface class HintDotLog {
  /// A problem the developer should see: a rejected event name, an unwritable file.
  void warn(String message);
}

/// A log that drops everything.
final class NullLog implements HintDotLog {
  /// A log that drops everything.
  const NullLog();

  @override
  void warn(String message) {}
}

/// The outcome of one request: the HTTP status, 0 when no answer came.
final class HttpResult {
  /// An outcome with [status], the server's `Retry-After` and the answer's [body], if any.
  const HttpResult(this.status, [this.retryAfter, this.body]);

  /// The HTTP status. 0 for a network failure or a timeout.
  final int status;

  /// The server's `Retry-After`. Null when absent.
  final Duration? retryAfter;

  /// The answer's body as text. Null when there was none. Only the events the server refused are
  /// read from it.
  final String? body;
}

/// Sends one request. An implementation completes with status 0 instead of throwing.
abstract interface class HintDotTransport {
  /// Posts [body] (JSON) to [url].
  Future<HttpResult> post(String url, String body);
}

/// What the SDK needs from its surroundings: the Flutter layer passes the device's, tests pass
/// fakes.
final class HintDotHost {
  /// A host on [transport] with the SDK's files under [dataDirectory].
  HintDotHost({
    required this.transport,
    required this.dataDirectory,
    this.clock = const SystemClock(),
    this.log = const NullLog(),
    Random? random,
    Map<String, Object?> Function()? deviceProps,
  })  : random = random ?? Random.secure(),
        deviceProps = deviceProps ?? _noProps;

  /// Sends requests.
  final HintDotTransport transport;

  /// The root for the SDK's files. The SDK uses `hintdot/<key hash>/` inside it.
  final String dataDirectory;

  /// The device clock.
  final HintDotClock clock;

  /// Where warnings go.
  final HintDotLog log;

  /// The backoff jitter and the random part of ids.
  final Random random;

  /// The device properties for `session_start` (`os_version`, `device_model` …), read once per
  /// session. May throw: the SDK logs it and sends none.
  final Map<String, Object?> Function() deviceProps;

  static Map<String, Object?> _noProps() => const {};
}
