import 'dart:convert';

import 'stack_frame.dart';

/// One event as the SDK queues and sends it: an object of the server's `POST /v1/events`
/// `events` array.
final class HintDotEvent {
  /// An event. See the fields.
  HintDotEvent({
    required this.eventId,
    required this.name,
    required this.clientTime,
    required this.sessionId,
    required this.seq,
    required this.appVersion,
    required this.platform,
    this.installId,
    this.anonId,
    this.appBuild = '',
    this.screenName = '',
    this.engine = '',
    this.engineVersion = '',
    this.sessionNum = 0,
    this.props = const {},
    this.stack = '',
    this.frames = const [],
    this.log = '',
    this.text,
    this.errorEventId,
    this.repeats = 0,
  });

  /// A UUID v7 chosen here, so the server can drop a resent copy.
  final String eventId;

  /// The event name, already checked by `EventRules`.
  final String name;

  /// The device time the event happened at, UTC.
  final DateTime clientTime;

  /// The install id in full mode. Null in anonymous mode, and then not sent.
  final String? installId;

  /// The device's random id for the week, sent instead of [installId] when there is none. Null
  /// otherwise, and then not sent.
  final String? anonId;

  /// The SDK session the event belongs to. Null only for a user's message sent without consent: neither it nor
  /// [seq] is sent.
  final String? sessionId;

  /// The event's number within its session, from 0.
  final int seq;

  /// The app's version (`versionName`, `CFBundleShortVersionString`). Empty when unknown. Null is not sent.
  final String? appVersion;

  /// The build number (`versionCode`, `CFBundleVersion`). Empty when unknown, and then not sent.
  final String appBuild;

  /// The screen the event happened on. A `screen_view` names the screen it opens. Empty when
  /// unknown, and then not sent.
  final String screenName;

  /// `android` or `ios`. Null is not sent.
  final String? platform;

  /// The framework (`flutter`). Empty when unknown, and then not sent.
  final String engine;

  /// The framework's version. Empty when unknown, and then not sent.
  final String engineVersion;

  /// The install's number of the session, from 1, in full mode. 0 in anonymous mode, not sent.
  final int sessionNum;

  /// Custom properties, already checked by `EventRules`.
  final Map<String, Object?> props;

  /// An `error`'s stack trace. Empty for every other event, and then not sent.
  final String stack;

  /// An `error`'s stack as frames, which the server groups it by. Empty otherwise, not sent.
  final List<StackFrame> frames;

  /// The log lines a user chose to attach to a message. Empty for every other event, and then not sent.
  final String log;

  /// What the user wrote, for a `feedback` message only: its presence makes the event a message on the server.
  /// Null for every other event, and then not sent.
  final String? text;

  /// For an `error_repeat` only: the [eventId] of the error that came again. Null for every other event, and
  /// then neither it nor [repeats] is sent.
  final String? errorEventId;

  /// How many times that error came after the first, in the whole session so far.
  final int repeats;

  /// The event as one line of JSON, without a line break.
  String toJson() => jsonEncode({
        'event_id': eventId,
        'name': name,
        'client_timestamp': iso(clientTime),
        if (installId != null && installId!.isNotEmpty)
          'install_id': installId
        else if (anonId != null && anonId!.isNotEmpty)
          'anon_id': anonId,
        if (sessionId != null) 'session_id': sessionId,
        if (sessionId != null) 'seq': seq,
        if (appVersion != null) 'app_version': appVersion,
        if (appBuild.isNotEmpty) 'app_build': appBuild,
        if (screenName.isNotEmpty) 'screen_name': screenName,
        if (platform != null) 'platform': platform,
        if (engine.isNotEmpty) 'engine': engine,
        if (engineVersion.isNotEmpty) 'engine_version': engineVersion,
        if (sessionNum > 0) 'session_num': sessionNum,
        'props': props,
        if (stack.isNotEmpty) 'stack': stack,
        if (frames.isNotEmpty) 'frames': [for (final frame in frames) frame.toJson()],
        if (log.isNotEmpty) 'log': log,
        if (text != null) 'text': text,
        if (errorEventId != null) 'error_event_id': errorEventId,
        if (errorEventId != null) 'repeats': repeats,
      });

  /// A UTC time as the server reads it: ISO-8601 with milliseconds and `Z`.
  static String iso(DateTime time) {
    final utc = time.toUtc();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${utc.year.toString().padLeft(4, '0')}-${two(utc.month)}-${two(utc.day)}'
        'T${two(utc.hour)}:${two(utc.minute)}:${two(utc.second)}'
        '.${utc.millisecond.toString().padLeft(3, '0')}Z';
  }
}
