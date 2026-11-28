import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hintdot_flutter/src/core/dispatcher.dart';
import 'package:hintdot_flutter/src/core/event_queue.dart';
import 'package:hintdot_flutter/src/core/host.dart';
import 'package:hintdot_flutter/src/core/send_policy.dart';

import 'fakes.dart';

void main() {
  late TempDir temp;
  late FakeClock clock;
  late MemoryLog log;
  late String folder;

  setUp(() {
    temp = TempDir();
    clock = FakeClock();
    log = MemoryLog();
    folder = '${temp.path}${Platform.pathSeparator}queue';
  });
  tearDown(() => temp.dispose());

  EventQueue queue({int maxBytes = EventQueue.defaultMaxBytes}) =>
      EventQueue(folder, clock, log, seeded(), maxBytes: maxBytes);

  String line(int n) => '{"name":"e$n"}';

  group('EventQueue', () {
    test('nothing is written before the first event', () {
      queue().persist();
      expect(Directory(folder).existsSync(), isFalse);
    });

    test('events survive a new queue on the same folder, oldest batch first', () {
      final first = queue();
      first.append(line(1), essential: false);
      first.seal();
      clock.advance(const Duration(seconds: 1));
      first.append(line(2), essential: false);
      first.persist();

      final again = queue();
      expect(again.count(), 2);
      again.seal();
      expect(again.oldest()!.lines, [line(1)]);
    });

    test('a batch is sealed at the server limit', () {
      final q = queue();
      for (var i = 0; i < EventQueue.maxEventsPerFile; i++) {
        q.append(line(i), essential: false);
      }
      expect(q.hasSealed(), isTrue);
      expect(q.oldest()!.lines, hasLength(EventQueue.maxEventsPerFile));
    });

    test('a torn line is skipped and the next event starts a line of its own', () {
      Directory(folder).createSync(recursive: true);
      File('$folder${Platform.pathSeparator}current.ndjson').writeAsStringSync('${line(1)}\n{"name":"e2"');
      final q = queue()..append(line(3), essential: false);
      q.seal();
      expect(q.oldest()!.lines, [line(1), line(3)]);
      expect(log.warnings.single, contains('unreadable'));
    });

    test('a split keeps both halves in place of the original', () {
      final q = queue();
      for (var i = 0; i < 4; i++) {
        q.append(line(i), essential: false);
      }
      q.seal();
      final file = q.oldest()!;
      expect(q.split(file), isTrue);
      expect(q.oldest()!.lines, [line(0), line(1)]);
      expect(q.count(), 4);
      expect(q.split(QueuedFile('x.ndjson', [line(9)])), isFalse);
    });

    test('the size cap drops the oldest batch, never for a session event', () {
      final q = queue(maxBytes: 40);
      q.append(line(1), essential: false);
      q.seal();
      q.append(line(2), essential: false);
      q.seal();
      q.append('{"name":"session_start","pad":"xxxxxxxxxxxx"}', essential: true);
      expect(q.count(), 3, reason: 'an essential event drops nothing');
      q.append(line(3), essential: false);
      expect(log.warnings.where((w) => w.contains('full')), isNotEmpty);
      q.seal();
      expect(q.oldest()!.lines, ['{"name":"session_start","pad":"xxxxxxxxxxxx"}', line(3)],
          reason: 'both older batches went to make room');
    });

    test('a batch older than the server accepts is dropped', () {
      final q = queue()..append(line(1), essential: false);
      q.seal();
      clock.advance(EventQueue.maxAge + const Duration(days: 1));
      q.append(line(2), essential: false);
      q.seal();
      expect(q.oldest()!.lines, [line(2)]);
      expect(log.warnings.single, contains('older than'));
    });

    test('clear deletes everything', () {
      final q = queue()..append(line(1), essential: false);
      q.seal();
      q.append(line(2), essential: false);
      q.clear();
      expect(q.count(), 0);
      expect(queue().count(), 0);
    });
  });

  group('SendPolicy', () {
    test('status decides the action', () {
      final random = seeded();
      expect(SendPolicy.decide(const HttpResult(202), 1, random).action, SendAction.delete);
      expect(SendPolicy.decide(const HttpResult(401), 1, random).action, SendAction.stop);
      expect(SendPolicy.decide(const HttpResult(413), 1, random).action, SendAction.split);
      expect(SendPolicy.decide(const HttpResult(400), 1, random).action, SendAction.drop);
      for (final status in [0, 408, 429, 503]) {
        expect(SendPolicy.decide(HttpResult(status), 1, random).action, SendAction.retry);
      }
      expect(SendPolicy.decide(const HttpResult(429, Duration(hours: 1)), 1, random).delay, const Duration(hours: 1));
    });

    test('backoff doubles from about 30 s and stays under 15 minutes', () {
      final random = seeded();
      final first = SendPolicy.backoff(1, random);
      expect(first.inSeconds, inInclusiveRange(24, 36));
      expect(SendPolicy.backoff(30, random), lessThanOrEqualTo(SendPolicy.maxBackoff));
    });
  });

  group('Dispatcher', () {
    late FakeTransport transport;
    late EventQueue q;
    late Dispatcher dispatcher;

    setUp(() {
      transport = FakeTransport();
      q = queue();
      dispatcher = Dispatcher(q, transport, clock, log, seeded(), const DispatcherSettings(
          url: 'http://x/api/v1/events', apiKey: 'key', sdk: 'flutter/0.1.0', debug: true,
          interval: Duration(seconds: 30)));
    });

    test('a batch goes in the envelope with this attempt\'s time and is deleted when stored', () async {
      q.append(line(1), essential: false);
      await dispatcher.tick();
      expect(transport.bodies.single, {
        'api_key': 'key',
        'sent_at': '2026-11-23T12:00:00.000Z',
        'sdk': 'flutter/0.1.0',
        'debug': true,
        'events': [
          {'name': 'e1'}
        ],
      });
      expect(q.count(), 0);
    });

    test('a failure keeps the batch and backs off; 401 stops sending', () async {
      q.append(line(1), essential: false);
      transport.status = 503;
      await dispatcher.tick();
      dispatcher.flush();
      await dispatcher.tick();
      expect(transport.bodies, hasLength(1), reason: 'the backoff runs');
      clock.advance(const Duration(minutes: 1));
      transport.status = 401;
      await dispatcher.tick();
      expect(dispatcher.stopped, isTrue);
      expect(q.count(), 1, reason: 'kept for a corrected key');
    });

    /* Scenarios N6 and N7. */
    test('a batch too large is sent in halves and a single event too large is dropped', () async {
      q.append(line(1), essential: false);
      q.append(line(2), essential: false);
      transport.status = 413;
      for (var i = 0; i < 5 && q.count() > 0; i++) {
        await dispatcher.tick();
      }
      expect([for (final body in transport.bodies) (body['events'] as List).length], [2, 1, 1]);
      expect(q.count(), 0);
      expect(log.warnings.where((w) => w.contains('413')), hasLength(2));
    });
  });
}
