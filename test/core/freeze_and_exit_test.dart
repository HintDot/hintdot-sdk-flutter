import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hintdot_flutter/src/core/hintdot_client.dart';
import 'package:hintdot_flutter/src/core/hintdot_config.dart';
import 'package:hintdot_flutter/src/core/hintdot_event.dart';
import 'package:hintdot_flutter/src/core/process_exit.dart';

import 'fakes.dart';

const _pid = 4242;
const _noGap = Duration(milliseconds: 500);

void main() {
  late TempDir temp;
  late FakeClock clock;
  late FakeTransport transport;
  late MemoryLog log;
  late List<bool> watch;

  setUp(() {
    temp = TempDir();
    clock = FakeClock();
    transport = FakeTransport();
    log = MemoryLog();
    watch = [];
  });
  tearDown(() => temp.dispose());

  HintDotClient client(
          {HintDotMode mode = HintDotMode.anonymous, int processId = _pid, List<ProcessExit> exits = const []}) =>
      testClient(temp, clock, transport, log,
          mode: mode, processId: processId, recentExits: exits, watchHangs: (on, _) => watch.add(on));

  Future<List<Map<String, Object?>>> sent(HintDotClient c, String name) async {
    for (var i = 0; i < 10 && c.queue.count() > 0; i++) {
      c.flush();
      await c.tick();
    }
    return [for (final e in transport.events) if (e['name'] == name) e];
  }

  Map<String, Object?> props(Map<String, Object?> e) => (e['props'] as Map).cast<String, Object?>();

  /* The app does not answer for [duration] from now, then answers. */
  void freeze(HintDotClient c, Duration duration, {Duration gap = _noGap}) {
    final since = clock.utcNow;
    clock.advance(duration);
    c.freeze(since, duration, gap);
  }

  group('a freeze the app came back from', () {
    /* Scenario K5. */
    test('is reported from its start with its length, a shorter one is not', () async {
      final c = client()..start();
      clock.advance(const Duration(seconds: 10));
      freeze(c, const Duration(milliseconds: 1900));
      final since = clock.utcNow;
      freeze(c, const Duration(seconds: 6));

      final event = (await sent(c, 'freeze')).single;
      expect(event['client_timestamp'], HintDotEvent.iso(since));
      expect(props(event), {'duration_ms': 6000});
    });

    /* Scenario K6. */
    test('is reported when the app went to the background right after it', () async {
      final c = client()..start();
      final since = clock.utcNow;
      clock.advance(const Duration(seconds: 3));
      await c.setActive(false);
      c.freeze(since, const Duration(seconds: 3), _noGap);
      expect(await sent(c, 'freeze'), hasLength(1));
    });

    /* Scenario K7. */
    test('is not a suspended process', () async {
      final c = client()..start();
      freeze(c, const Duration(seconds: 20), gap: const Duration(seconds: 18));
      expect(await sent(c, 'freeze'), isEmpty);
    });

    /* Scenario K9. */
    test('is reported twenty times a session, and a new session counts afresh', () async {
      final c = client()..start();
      for (var i = 0; i < HintDotClient.maxFreezesPerSession + 1; i++) {
        freeze(c, const Duration(seconds: 2));
      }
      expect(await sent(c, 'freeze'), hasLength(HintDotClient.maxFreezesPerSession));
      await c.setActive(false);
      clock.advance(const Duration(minutes: 31));
      await c.setActive(true);
      freeze(c, const Duration(seconds: 2));
      expect(await sent(c, 'freeze'), hasLength(HintDotClient.maxFreezesPerSession + 1));
    });

    /* Scenario K10. */
    test('is not reported without consent, from before the session or when it timed the session out', () async {
      final c = client(mode: HintDotMode.full)..start();
      freeze(c, const Duration(seconds: 5));
      final before = clock.utcNow.subtract(const Duration(seconds: 1));
      c.setConsent(true);
      clock.advance(const Duration(seconds: 4));
      c.freeze(before, const Duration(seconds: 5), _noGap);
      freeze(c, const Duration(minutes: 30));
      expect(await sent(c, 'freeze'), isEmpty);
    });
  });

  /* Scenario K10. */
  test('the watch runs only while the app is in front and collects', () async {
    final c = client(mode: HintDotMode.full)..start();
    expect(watch, isEmpty, reason: 'no answer yet');
    c.setConsent(true);
    expect(watch, [true]);
    await c.setActive(false);
    await c.setActive(false);
    expect(watch, [true, false]);
    await c.setActive(true);
    c.setOptOut(true);
    expect(watch, [true, false, true, false]);
    c.setOptOut(false);
    c.setConsent(true);
    c.quit();
    expect(watch, [true, false, true, false, true, false]);
  });

  test('an app launched in the background is watched once it comes to the front', () async {
    final c = client()..start(active: false);
    expect(watch, isEmpty);
    await c.setActive(true);
    expect(watch, [true]);
  });

  group('a session left open', () {
    ProcessExit exit(int reason, {int importance = 100, int pid = _pid, DateTime? at}) =>
        ProcessExit(processId: pid, at: at ?? clock.utcNow, reason: reason, importance: importance);

    /* Leaves a session open for a minute, with the mark the native watch writes when [marked], and returns its end. */
    Future<Map<String, Object?>> endAfter(List<ProcessExit> Function() exits,
        {int pid = _pid, int? marked}) async {
      final killed = client(processId: pid)..start();
      clock.advance(const Duration(minutes: 1));
      await killed.tick();
      if (marked != null) {
        File('${killed.directory}/hang').writeAsStringSync('$marked ${clock.utcNow.millisecondsSinceEpoch}');
      }
      clock.advance(const Duration(minutes: 1));
      final next = client(processId: _pid + 1, exits: exits())..start();
      final end = (await sent(next, 'session_end')).single;
      expect(File('${next.directory}/hang').existsSync(), isFalse, reason: 'the mark is read once');
      return props(end);
    }

    /* Scenario K11. */
    test('each exit reason gives its cause', () {
      String cause(int reason, {bool stalled = false}) => ExitCause.of(exit(reason), stalled: stalled).cause;
      expect(cause(4), 'crash');
      expect(cause(5, stalled: true), 'crash');
      expect(cause(6), 'hang');
      expect(ExitCause.of(exit(6), stalled: false).anr, isTrue);
      expect(cause(3, stalled: true), 'memory');
      expect(cause(10), 'user');
      expect(cause(11), 'user');
      expect(cause(10, stalled: true), 'hang');
      expect(ExitCause.of(exit(10), stalled: true).anr, isFalse);
      expect(cause(2), 'unknown', reason: 'some devices say SIGNALED for a low-memory kill, others for any');
      expect(ExitCause.of(null, stalled: false).cause, 'unknown');
      expect(ExitCause.of(exit(6, importance: 200), stalled: false).foreground, isTrue);
      expect(ExitCause.of(exit(6, importance: 400), stalled: false).foreground, isFalse);
    });

    /* Scenario K11. */
    test('ends as a hang Android confirmed after an ANR', () async {
      final end = await endAfter(() => [exit(6)]);
      expect(end, containsPair('cause', 'hang'));
      expect(end, containsPair('anr', true));
      expect(end, containsPair('foreground', true));
    });

    /* Scenario K12. */
    test('a record of another run is ignored', () async {
      final old = clock.utcNow.subtract(const Duration(days: 3));
      final end = await endAfter(() => [exit(6, pid: 7), exit(4, at: old)]);
      expect(end, containsPair('cause', 'unknown'));
      expect(end, isNot(contains('foreground')));
    });

    /* Scenario K13. */
    test('a state without a process id is recovered as before', () async {
      final end = await endAfter(() => [exit(6, pid: 0)], pid: 0, marked: 0);
      expect(end, containsPair('cause', 'unknown'));
    });

    /* Scenario K14: a device whose service fails hands in no records. */
    test('records that cannot be read change nothing', () async {
      expect(await endAfter(() => const []), containsPair('cause', 'unknown'));
    });

    /* Scenario K15. */
    test('ends as a hang from its start when the watch left its mark', () async {
      final frozenAt = clock.utcNow.add(const Duration(minutes: 1));
      final end = await endAfter(() => const [], marked: _pid);
      expect(end, containsPair('cause', 'hang'));
      expect(end, containsPair('stalled_at', HintDotEvent.iso(frozenAt)));
      expect(end, isNot(contains('anr')));
    });

    /* Scenario K15. */
    test('a mark of another run is ignored', () async {
      expect(await endAfter(() => const [], marked: 7), containsPair('cause', 'unknown'));
    });
  });
}
