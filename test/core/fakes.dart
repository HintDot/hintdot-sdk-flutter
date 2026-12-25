import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:hintdot_flutter/src/core/hintdot_client.dart';
import 'package:hintdot_flutter/src/core/hintdot_config.dart';
import 'package:hintdot_flutter/src/core/host.dart';
import 'package:hintdot_flutter/src/core/process_exit.dart';

/// A clock the test moves by hand.
final class FakeClock implements HintDotClock {
  FakeClock([DateTime? start]) : _now = start ?? DateTime.utc(2026, 11, 23, 12);

  DateTime _now;

  /// Called at every read: a test looks at what is on disk in the middle of an SDK call.
  void Function()? onRead;

  @override
  DateTime get utcNow {
    onRead?.call();
    return _now;
  }

  set utcNow(DateTime value) => _now = value;

  void advance(Duration by) => utcNow = utcNow.add(by);
}

/// Records every request and answers with [status].
final class FakeTransport implements HintDotTransport {
  int status = 200;
  Duration? retryAfter;
  String? answer;
  final List<Map<String, Object?>> bodies = [];

  /// While set and not completed, every request waits for it before it is answered.
  Completer<void>? hold;

  /// The request on the wire, or the next one, gets no answer. Cleared by it.
  bool failNext = false;

  @override
  Future<HttpResult> post(String url, String body) async {
    bodies.add(jsonDecode(body) as Map<String, Object?>);
    final gate = hold;
    if (gate != null) {
      await gate.future;
    }
    if (failNext) {
      failNext = false;
      return const HttpResult(0);
    }
    return HttpResult(status, retryAfter, answer);
  }

  @override
  void renew() {}

  /// Every event sent so far, in order.
  List<Map<String, Object?>> get events =>
      [for (final body in bodies) ...(body['events'] as List).cast<Map<String, Object?>>()];
}

/// Keeps the warnings.
final class MemoryLog implements HintDotLog {
  final List<String> warnings = [];

  @override
  void warn(String message) => warnings.add(message);
}

/// A fresh folder under the system temp, deleted by [dispose].
final class TempDir {
  TempDir() : path = Directory.systemTemp.createTempSync('hintdot_flutter_test').path;

  final String path;

  void dispose() {
    final dir = Directory(path);
    if (dir.existsSync()) {
      dir.deleteSync(recursive: true);
    }
  }
}

/// A seeded random source, so ids and jitter repeat between runs.
Random seeded() => Random(7);

/// The client every client test uses: an Android app on a Pixel, on the given fakes.
HintDotClient testClient(TempDir temp, FakeClock clock, FakeTransport transport, MemoryLog log,
        {HintDotMode mode = HintDotMode.anonymous,
        String version = '1.0.0',
        String build = '10',
        bool reportErrors = true,
        String? dataDirectory,
        int processId = 0,
        List<ProcessExit> recentExits = const [],
        void Function(bool on, String markPath)? watchHangs}) =>
    HintDotClient(
      HintDotConfig(
        apiKey: 'key',
        endpoint: 'http://localhost:8080/',
        mode: mode,
        appVersion: version,
        appBuild: build,
        platform: 'android',
        sdk: 'flutter/0.1.0',
        engine: 'flutter',
        engineVersion: '3.47.1',
        reportErrors: reportErrors,
      ),
      HintDotHost(
        transport: transport,
        dataDirectory: dataDirectory ?? temp.path,
        clock: clock,
        log: log,
        random: seeded(),
        deviceProps: () => {'device_model': 'Pixel 9', 'device_type': 'mobile'},
        processId: processId,
        recentExits: recentExits,
        watchHangs: watchHangs,
      ),
    );
