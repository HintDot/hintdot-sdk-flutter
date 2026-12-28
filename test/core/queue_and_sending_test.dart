import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hintdot_flutter/src/core/dispatcher.dart';
import 'package:hintdot_flutter/src/core/event_queue.dart';
import 'package:hintdot_flutter/src/core/hintdot_client.dart';
import 'package:hintdot_flutter/src/core/host.dart';
import 'package:hintdot_flutter/src/core/send_policy.dart';
import 'package:hintdot_flutter/src/core/uuid_v7.dart';

import 'fakes.dart';

void main() {
  final held = <String>{};
  late TempDir temp;
  late FakeClock clock;
  late MemoryLog log;
  late String folder;

  setUp(() {
    temp = TempDir();
    clock = FakeClock();
    log = MemoryLog();
    folder = '${temp.path}${Platform.pathSeparator}queue';
    held.clear();
  });
  tearDown(() => temp.dispose());

  /* Files another process holds open: deleting them fails, writing other files does not. */
  void deleteUnlessHeld(File file) {
    if (held.contains(file.uri.pathSegments.last)) {
      throw FileSystemException('The file is used by another process.', file.path);
    }
    if (file.existsSync()) {
      file.deleteSync();
    }
  }

  EventQueue queue({int maxBytes = EventQueue.defaultMaxBytes}) =>
      EventQueue(folder, clock, log, seeded(), maxBytes: maxBytes, deleteFile: deleteUnlessHeld);

  String line(int n) => '{"name":"e$n"}';

  const start = '{"name":"session_start","n":0}';
  const end = '{"name":"session_end","n":3}';

  String path(String name) => '$folder${Platform.pathSeparator}$name';

  /* The sealed files on disk, by name. A folder of a batch's name is not one, nor is a marker. */
  List<String> sealedNames() => [
        for (final entity in Directory(folder).listSync())
          if (entity is File && entity.path.endsWith('.ndjson') && !entity.path.endsWith('current.ndjson'))
            entity.uri.pathSegments.last
      ]..sort();

  /* Sends everything the queue holds, the way the dispatcher does, and returns the lines in sending order. */
  List<String> drain(EventQueue q) {
    q.seal();
    final sent = <String>[];
    for (var file = q.oldest(); file != null; file = q.oldest()) {
      sent.addAll(file.lines);
      q.delete(file);
      expect(sent.length, lessThan(1000), reason: 'the same batch is sent again and again');
    }
    return sent;
  }

  final fullCap = start.length + 1 + end.length + 1 + 2 * (line(4).length + 1);

  /* A queue with one sealed batch of a start, two ordinary events and an end, and room for two more. */
  (EventQueue, String) fullQueue() {
    final q = queue(maxBytes: fullCap);
    q
      ..append(start, essential: true)
      ..append(line(1), essential: false)
      ..append(line(2), essential: false)
      ..append(end, essential: true)
      ..seal();
    final name = sealedNames().single;
    return (q, name.substring(0, name.length - '.ndjson'.length));
  }

  /* Every queued line, oldest batch first. Deletes the batches unless [keep]. */
  List<String> read(EventQueue q, {bool keep = false}) {
    final lines = <String>[];
    for (final name in sealedNames()) {
      lines.addAll(File(path(name)).readAsLinesSync().where((l) => l.isNotEmpty));
    }
    if (!keep) {
      for (var file = q.oldest(); file != null; file = q.oldest()) {
        q.delete(file);
      }
    }
    return lines;
  }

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
      expect(q.split(file), SplitOutcome.split);
      expect(q.oldest()!.lines, [line(0), line(1)]);
      expect(q.count(), 4);
      expect(q.split(QueuedFile('x.ndjson', [line(9)])), SplitOutcome.singleEvent);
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

    /* Scenario Q8: a kept copy that cannot be written leaves the batch whole, over the cap, and throws nothing. */
    test('a kept copy that cannot be written leaves the batch whole', () {
      final (q, stem) = fullQueue();
      final blocked = Directory(path('$stem-k.ndjson'))..createSync();

      q
        ..append(line(4), essential: false)
        ..seal();
      expect(read(q, keep: true), [start, line(1), line(2), end, line(4)], reason: 'nothing dropped, past the cap');
      expect(log.warnings.where((w) => w.contains('Could not write queued batch')), hasLength(1));

      blocked.deleteSync();
      q
        ..append(line(5), essential: false)
        ..seal();
      expect(read(q), [start, end, line(4), line(5)],
          reason: 'the next event makes room from the first batch once the disk takes writes again');
    });

    /* Scenario Q8: a batch that cannot be read is not taken for an empty one: it is neither dropped nor lost. */
    test('a batch that cannot be read is kept', () {
      final (q, stem) = fullQueue();
      final file = File(path('$stem.ndjson'));
      final content = file.readAsStringSync();
      file.deleteSync();
      final standIn = Directory(file.path)..createSync();

      q.append(line(4), essential: false);
      expect(q.oldest(), isNull, reason: 'nothing to send while it cannot be read');

      standIn.deleteSync();
      file.writeAsStringSync(content);
      final oldest = q.oldest()!;
      expect(oldest.name, '$stem.ndjson', reason: 'still queued, with its session start');
      expect(oldest.lines, [start, line(1), line(2), end]);
      expect(log.warnings.where((w) => w.contains('Could not read queued batch')), isNotEmpty);
    });

    /* Scenario Q8: a half that cannot be written leaves the batch whole and no half beside it. */
    for (final half in ['-a', '-b']) {
      test('a split that cannot write its $half half leaves the batch whole', () {
        final q = queue();
        for (var i = 0; i < 4; i++) {
          q.append(line(i), essential: false);
        }
        q.seal();
        final file = q.oldest()!;
        final stem = file.name.substring(0, file.name.length - '.ndjson'.length);
        final blocked = Directory(path('$stem$half.ndjson'))..createSync();

        expect(q.split(file), SplitOutcome.failed);
        expect(sealedNames(), [file.name], reason: 'no half is left to be sent twice');
        expect(q.oldest()!.lines, file.lines);
        expect(q.count(), 4);

        blocked.deleteSync();
        expect(q.split(q.oldest()!), SplitOutcome.split);
        expect(sealedNames(), ['$stem-a.ndjson', '$stem-b.ndjson']);
      });
    }

    /* Scenario Q5: making room keeps the session starts and ends of the batches it empties. */
    test('the size cap keeps the session starts and ends of the oldest batches', () {
      const start = '{"name":"session_start","n":0}';
      const end = '{"name":"session_end","n":3}';
      /* Room for the start, the end and two ordinary events. */
      final q = queue(maxBytes: start.length + 1 + end.length + 1 + 2 * (line(4).length + 1));
      q
        ..append(start, essential: true)
        ..append(line(1), essential: false)
        ..append(line(2), essential: false)
        ..append(end, essential: true)
        ..seal()
        ..append(line(4), essential: false)
        ..append(line(5), essential: false)
        ..seal();
      expect(log.warnings.where((w) => w.contains('kept its session starts and ends')), hasLength(1));

      q
        ..append(line(6), essential: false)
        ..seal()
        ..append(line(7), essential: false)
        ..seal();
      final read = <String>[];
      for (var file = q.oldest(); file != null; file = q.oldest()) {
        read.addAll(file.lines);
        q.delete(file);
      }
      expect(read, [start, end, line(6), line(7)],
          reason: 'the kept start and end stay first, the next batch of ordinary events made room');
    });

    /* Scenario Q3: batches sealed in one millisecond, or after the clock stepped back, still leave in order. */
    test('batches sealed in one millisecond keep their order', () {
      final q = queue();
      for (var i = 0; i < 20; i++) {
        q
          ..append(line(i), essential: false)
          ..seal();
      }
      clock.advance(const Duration(hours: -1));
      q
        ..append(line(20), essential: false)
        ..seal();
      final read = <String>[];
      for (var file = q.oldest(); file != null; file = q.oldest()) {
        read.addAll(file.lines);
        q.delete(file);
      }
      expect(read, [for (var i = 0; i <= 20; i++) line(i)]);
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

    /* Scenario Q9a: making room from a batch that cannot be deleted leaves it whole and no kept copy beside it. */
    test('making room from a batch that cannot be deleted leaves it whole', () {
      final (q, stem) = fullQueue();
      held.add('$stem.ndjson');

      q
        ..append(line(4), essential: false)
        ..persist();

      expect(sealedNames(), ['$stem.ndjson'], reason: 'the kept copy was taken back');
      expect(q.count(), 5);
      expect(queue(maxBytes: fullCap).count(), 5, reason: 'a reopened queue sees the same events');
      expect(drain(queue(maxBytes: fullCap)).where((l) => l == start), hasLength(1));
    });

    /* Scenario Q9b: a split whose original cannot be deleted leaves it whole and no half beside it. */
    test('a split whose batch cannot be deleted leaves it whole', () {
      final q = queue();
      for (var i = 0; i < 4; i++) {
        q.append(line(i), essential: false);
      }
      q.seal();
      final file = q.oldest()!;
      held.add(file.name);

      expect(q.split(file), SplitOutcome.failed);
      expect(sealedNames(), [file.name], reason: 'the halves were taken back');
      expect(q.count(), 4);
      expect(queue().count(), 4, reason: 'a reopened queue sees the same events');

      held.clear();
      expect(q.split(q.oldest()!), SplitOutcome.split, reason: 'split at a later attempt');
      expect(drain(q), [for (var i = 0; i < 4; i++) line(i)]);
    });

    /* Scenario Q9c: a kept copy that cannot be taken back is not sent while its batch is on disk. */
    test('a kept copy that cannot be taken back is not sent', () {
      final (q, stem) = fullQueue();
      held
        ..add('$stem.ndjson')
        ..add('$stem-k.ndjson');

      q
        ..append(line(4), essential: false)
        ..persist();

      expect(sealedNames(), ['$stem-k.ndjson', '$stem.ndjson']);
      expect(q.count(), 5);
      final reopened = queue(maxBytes: fullCap);
      expect(reopened.count(), 5, reason: 'a reopened queue sees the same events');
      expect(reopened.oldest()!.name, '$stem.ndjson', reason: 'the batch is sent, not its copy');

      final sent = drain(reopened);
      expect(sent.where((l) => l == start), hasLength(1));
      expect(sent, hasLength(5));
      expect(drain(queue(maxBytes: fullCap)), isEmpty, reason: 'nothing comes back after another restart');

      held.clear();
      expect(queue(maxBytes: fullCap).oldest(), isNull);
      expect(Directory(folder).listSync(), isEmpty, reason: 'the files are deleted once they can be');
    });

    /* Scenario Q9c: a split half that cannot be taken back is not sent while its batch is on disk. */
    test('a split half that cannot be taken back is not sent', () {
      final q = queue();
      for (var i = 0; i < 4; i++) {
        q.append(line(i), essential: false);
      }
      q.seal();
      final file = q.oldest()!;
      final stem = file.name.substring(0, file.name.length - '.ndjson'.length);
      held
        ..add(file.name)
        ..add('$stem-a.ndjson');

      expect(q.split(file), SplitOutcome.failed);
      expect(sealedNames(), ['$stem-a.ndjson', file.name]);
      expect(q.count(), 4);
      final reopened = queue();
      expect(reopened.count(), 4, reason: 'a reopened queue sees the same events');
      expect(drain(reopened), [for (var i = 0; i < 4; i++) line(i)]);
    });

    /* Scenario Q9d: a batch too old or with nothing readable that cannot be deleted is skipped, not read forever. */
    test('an old or empty batch that cannot be deleted is skipped', () {
      final q = queue()..append(line(1), essential: false);
      q.seal();
      final old = sealedNames().single;
      clock.advance(EventQueue.maxAge + const Duration(days: 1));
      final empty = '${UuidV7.create(clock.utcNow, seeded())}.ndjson';
      File(path(empty)).writeAsStringSync('{"torn');
      clock.advance(const Duration(seconds: 1));
      q
        ..append(line(2), essential: false)
        ..seal();
      held
        ..add(old)
        ..add(empty);

      expect(queue().oldest()!.lines, [line(2)]);
      expect(sealedNames(), hasLength(3), reason: 'the two are still on disk');

      held.clear();
      expect(queue().oldest()!.lines, [line(2)]);
      expect(sealedNames(), hasLength(1), reason: 'deleted once they can be');
    });

    /* Scenario Q9e: a sent batch that cannot be deleted is not sent again, also after a restart. */
    test('a sent batch that cannot be deleted is not sent again', () {
      final q = queue()..append(line(1), essential: false);
      q.seal();
      final file = q.oldest()!;
      held.add(file.name);

      q.delete(file);

      expect(q.oldest(), isNull);
      expect(q.hasSealed(), isFalse);
      expect(q.count(), 0);
      expect(File(path(file.name)).existsSync(), isTrue, reason: 'still on disk');
      final reopened = queue();
      expect(reopened.oldest(), isNull, reason: 'the marker keeps it out after a restart');
      expect(reopened.count(), 0);

      held.clear();
      expect(reopened.oldest(), isNull);
      expect(Directory(folder).listSync(), isEmpty, reason: 'the batch and its marker are deleted once they can be');
    });

    /* Scenario Q9e: without its marker a sent batch that cannot be deleted is sent again after a restart, with a warning. */
    test('a sent batch without its marker is sent again after a restart', () {
      final q = queue()..append(line(1), essential: false);
      q.seal();
      final file = q.oldest()!;
      held.add(file.name);
      final stem = file.name.substring(0, file.name.length - '.ndjson'.length);
      Directory(path('$stem.done')).createSync();

      q.delete(file);

      expect(q.oldest(), isNull, reason: 'not again in this run');
      expect(log.warnings.where((w) => w.contains('will be sent again after a restart')), hasLength(1));
      expect(queue().oldest()!.lines, [line(1)]);
    });

    /* Scenario Q9f: a kill between writing the copies and deleting the batch leaves the batch the one to send. */
    test('a kill before the batch went leaves it the one to send', () {
      final q = queue();
      q
        ..append(start, essential: true)
        ..append(line(1), essential: false)
        ..append(line(2), essential: false)
        ..append(end, essential: true)
        ..seal();
      final name = sealedNames().single;
      final stem = name.substring(0, name.length - '.ndjson'.length);
      File(path('$stem-k.ndjson')).writeAsStringSync('$start\n$end\n');
      File(path('$stem-a.ndjson')).writeAsStringSync('$start\n${line(1)}\n');
      File(path('$stem-b.ndjson')).writeAsStringSync('${line(2)}\n$end\n');

      final reopened = queue();

      expect(reopened.count(), 4);
      expect(drain(reopened), [start, line(1), line(2), end]);
      expect(sealedNames(), isEmpty);
    });

    /* Scenario Q9g: files that cannot be deleted on a "no" are never sent. */
    test('cleared files that cannot be deleted are never sent', () {
      final q = queue()..append(line(1), essential: false);
      q.seal();
      q
        ..append(line(2), essential: false)
        ..persist();
      held
        ..add(sealedNames().single)
        ..add('current.ndjson');

      q.clear();

      expect(q.count(), 0);
      expect(drain(q), isEmpty);
      final reopened = queue();
      expect(reopened.count(), 0, reason: 'a reopened queue sends nothing either');
      expect(drain(reopened), isEmpty);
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
          url: 'http://x/v1/events', apiKey: 'key', sdk: 'flutter/0.1.0',
          interval: Duration(seconds: 30)));
    });

    test('a batch goes in the envelope with this attempt\'s time and is deleted when stored', () async {
      q.append(line(1), essential: false);
      await dispatcher.tick();
      expect(transport.bodies.single, {
        'api_key': 'key',
        'sent_at': '2026-11-23T12:00:00.000Z',
        'sdk': 'flutter/0.1.0',
        'events': [
          {'name': 'e1'}
        ],
      });
      expect(q.count(), 0);
    });

    /* Scenario N14: a flush during a backoff sends when it ends, not at a longer interval. */
    test('a flush during a backoff sends when the backoff ends', () async {
      dispatcher = Dispatcher(q, transport, clock, log, seeded(), const DispatcherSettings(
          url: 'http://x/v1/events', apiKey: 'key', sdk: 'flutter/0.1.0',
          interval: Duration(minutes: 10)));
      q.append(line(1), essential: false);
      transport.status = 503;
      transport.retryAfter = const Duration(minutes: 2);
      transport.hold = Completer<void>();
      final first = dispatcher.tick();
      /* Asked for while the request is on the wire: handling the 503 must not drop it. */
      dispatcher.flush();
      transport.hold!.complete();
      await first;
      transport.status = 200;

      clock.advance(const Duration(minutes: 2) - const Duration(milliseconds: 1));
      await dispatcher.tick();
      expect(transport.bodies, hasLength(1), reason: 'the backoff holds');

      clock.advance(const Duration(milliseconds: 1));
      await dispatcher.tick();
      expect(transport.bodies, hasLength(2), reason: 'at the end of the backoff');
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

    /* Scenario N12: a batch too large whose halves cannot be written stays, waits a backoff, and is split later. */
    test('a batch too large that cannot be split waits and is split later', () async {
      for (var i = 0; i < 4; i++) {
        q.append(line(i), essential: false);
      }
      q.seal();
      final name = q.oldest()!.name;
      final blocked = Directory(path('${name.substring(0, name.length - '.ndjson'.length)}-b.ndjson'))..createSync();
      transport.status = 413;

      await dispatcher.tick();
      expect(q.oldest()!.lines, hasLength(4), reason: 'the batch is kept whole');
      expect(sealedNames(), [name], reason: 'and no half beside it');

      dispatcher.flush();
      await dispatcher.tick();
      expect(transport.bodies, hasLength(1), reason: 'a pause before the next attempt, a flush included');

      blocked.deleteSync();
      clock.advance(SendPolicy.maxBackoff);
      await dispatcher.tick();
      transport.status = 200;
      await dispatcher.tick();
      await dispatcher.tick();

      expect([for (final body in transport.bodies) (body['events'] as List).length], [4, 4, 2, 2],
          reason: 'sent whole again, split at its 413, then both halves');
      expect([for (final body in transport.bodies.skip(2)) for (final e in body['events'] as List) e['name']],
          ['e0', 'e1', 'e2', 'e3']);
      expect(q.count(), 0);
    });
  });

  /* Scenario N17. */
  group('back to the front', () {
    late TempDir temp;
    late FakeClock clock;
    late FakeTransport transport;
    late HintDotClient c;

    setUp(() async {
      temp = TempDir();
      clock = FakeClock();
      transport = FakeTransport();
      c = testClient(temp, clock, transport, MemoryLog())..start();
      c.flush();
      await c.tick();
      transport.bodies.clear();
    });
    tearDown(() => temp.dispose());

    /* Leaves the app with the request of the leaving on the wire: the system suspends the app before the answer. */
    Future<void> leave() {
      transport.hold = Completer<void>();
      return c.setActive(false);
    }

    void answer(int status) {
      transport.status = status;
      transport.hold!.complete();
      transport.hold = null;
    }

    List<Object?> ids() => [for (final e in transport.events) e['event_id']];

    test('an answer lost while the app was suspended does not hold the events back', () async {
      final leaving = leave();
      clock.advance(const Duration(minutes: 2));
      answer(0);
      await leaving;
      transport.status = 200;
      transport.bodies.clear();

      await c.setActive(true);
      await c.tick();
      await c.tick();
      expect([for (final e in transport.events) (e['props'] as Map)['focused']], [false, true]);
      expect(c.queue.count(), 0);
    });

    test('a request still on the wire at the return finishes, and without an answer the next goes at once', () async {
      final leaving = leave();
      clock.advance(const Duration(minutes: 2));
      await c.setActive(true);
      await c.tick();
      expect(transport.bodies, hasLength(1), reason: 'one request at a time');

      final sent = ids().single;
      final gate = transport.hold!;
      transport.hold = null;
      transport.failNext = true;
      gate.complete();
      await leaving;
      await c.tick();
      expect(ids().where((id) => id == sent), hasLength(2), reason: 'the same event again, by its id');
      expect(c.queue.count(), 0);
    });

    test('without a network one attempt is made, then the pause runs as before', () async {
      final leaving = leave();
      clock.advance(const Duration(minutes: 2));
      answer(0);
      await leaving;
      transport.bodies.clear();

      await c.setActive(true);
      await c.tick();
      expect(transport.bodies, hasLength(1), reason: 'the attempt of the return');
      clock.advance(const Duration(seconds: 20));
      await c.tick();
      expect(transport.bodies, hasLength(1), reason: 'the pause runs');

      transport.status = 200;
      clock.advance(const Duration(minutes: 2));
      /* The batch of the leaving, of the return and the heartbeat due by now. */
      for (var i = 0; i < 3; i++) {
        await c.tick();
      }
      expect(c.queue.count(), 0, reason: 'the network is back');
    });

    for (final status in [408, 429, 503]) {
      test('the pause after a $status stays', () async {
        transport.retryAfter = const Duration(minutes: 5);
        final leaving = leave();
        answer(status);
        await leaving;
        transport.status = 200;
        transport.bodies.clear();

        clock.advance(const Duration(minutes: 2));
        await c.setActive(true);
        await c.tick();
        expect(transport.bodies, isEmpty);
        clock.advance(const Duration(minutes: 3));
        await c.tick();
        expect(transport.bodies, hasLength(1));
      });
    }
  });
}
