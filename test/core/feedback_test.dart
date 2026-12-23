import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hintdot_flutter/src/core/dispatcher.dart';
import 'package:hintdot_flutter/src/core/event_queue.dart';
import 'package:hintdot_flutter/src/core/event_rules.dart';
import 'package:hintdot_flutter/src/core/feedback.dart';
import 'package:hintdot_flutter/src/core/hintdot_client.dart';
import 'package:hintdot_flutter/src/core/hintdot_config.dart';

import 'fakes.dart';

void main() {
  late TempDir temp;
  late FakeClock clock;
  late FakeTransport transport;
  late MemoryLog log;

  setUp(() {
    temp = TempDir();
    clock = FakeClock();
    transport = FakeTransport();
    log = MemoryLog();
  });
  tearDown(() => temp.dispose());

  bool isMessage(Map<String, Object?> e) => e['name'] == FeedbackRules.eventName;

  List<Map<String, Object?>> messages() => transport.events.where(isMessage).toList();

  Map<String, Object?> props(Map<String, Object?> e) => (e['props'] as Map).cast<String, Object?>();

  /* A started client whose first batch is sent: full mode after a yes, or anonymous. */
  Future<HintDotClient> collecting([HintDotMode mode = HintDotMode.full]) async {
    final c = testClient(temp, clock, transport, log, mode: mode)..start();
    if (mode == HintDotMode.full) {
      c.setConsent(true);
    }
    c.flush();
    await c.tick();
    return c;
  }

  /* Scenario P1. */
  test('a message goes with the next tick, with its text and category', () async {
    final c = await collecting();
    final before = transport.bodies.length;
    c.sendFeedback('The boss froze\nafter the second phase',
        category: HintDotFeedbackCategory.bug, props: {'level': '4'});
    await c.tick();

    expect(transport.bodies, hasLength(before + 1), reason: 'not at the interval');
    final message = messages().last;
    expect(message['text'], 'The boss froze\nafter the second phase');
    expect(props(message), {'level': '4', 'category': 'bug'});
    expect(message, isNot(contains('log')), reason: 'no details unless the user ticks the check');
  });

  /* Scenario P4: each category of the server's list goes as its name. */
  for (final category in HintDotFeedbackCategory.values) {
    test('the category ${category.name} goes as given', () async {
      final c = await collecting();
      c.sendFeedback('A message', category: category);
      await c.tick();
      expect(props(messages().last), {'category': category.name});
    });
  }

  /* Scenario P1: offline. */
  test('a message waits in the queue on disk while the send fails', () async {
    final c = await collecting();
    transport.status = 0;
    c.sendFeedback('Saved game lost');
    await c.tick();
    expect(c.queue.count(), greaterThan(0));

    transport.status = 200;
    clock.advance(const Duration(hours: 1));
    await c.tick();
    expect(messages().last['text'], 'Saved game lost');
  });

  /* Scenario P2. */
  for (final text in ['', '  \n\t ']) {
    test('a blank message is not sent: ${text.length} characters', () async {
      final c = await collecting();
      c.sendFeedback(text);
      c.flush();
      await c.tick();
      expect(messages(), isEmpty);
      expect(log.warnings, contains(contains('without text')));
    });
  }

  /* Scenario P3. */
  test('a long message is cut outside a surrogate pair', () async {
    final c = await collecting();
    final head = 'a' * (FeedbackRules.maxTextLength - 1);
    c.sendFeedback('$head😀tail');
    await c.tick();
    expect(messages().last['text'], head, reason: 'the pair is not split');
    expect(log.warnings, contains(contains('sent cut')));
  });

  /* Scenario P4: the category is an enum here, so only the app's own properties can break the rules. */
  test('bad properties and the app\'s own category are left out, the text still goes', () async {
    final c = await collecting();
    c.sendFeedback('Hi', category: HintDotFeedbackCategory.other, props: {'bad key': 1});
    c.sendFeedback('Too hard', props: {'category': 'bug'});
    await c.tick();
    expect(props(messages()[0]), {'category': 'other'});
    expect(props(messages()[1]), <String, Object?>{});
    expect(log.warnings, contains(contains('without its properties')));
  });

  /* Scenario P5. */
  test('the log goes only when the user attaches it', () async {
    final c = await collecting();
    for (var i = 0; i < 200; i++) {
      c.addLogLine("line $i of the app's log, padded to make it longer");
    }
    c.addLogLine('Saving to /data/user/0/com.example.app/files/save1.dat');
    c.sendFeedback('Without details');
    c.sendFeedback('With details', attachDetails: true);
    await c.tick();

    expect(messages()[0], isNot(contains('log')));
    final attached = messages()[1]['log'] as String;
    expect(attached.length, lessThanOrEqualTo(LogTail.maxLength));
    expect(attached, endsWith('Saving to save1.dat'), reason: 'the newest kept, the path cut to its file name');
    expect(attached, isNot(contains('com.example')));
    expect(attached, isNot(contains('line 0 ')), reason: 'the oldest dropped');
  });

  /* Scenario P6. */
  test('more than five messages a minute are dropped, with one warning', () async {
    final c = await collecting();
    for (var i = 0; i < FeedbackRules.maxPerMinute + 2; i++) {
      c.sendFeedback('message $i');
      clock.advance(const Duration(seconds: 5));
    }
    c.flush();
    await c.tick();
    expect(messages(), hasLength(FeedbackRules.maxPerMinute));
    expect(log.warnings.where((w) => w.contains('in a minute')), hasLength(1));

    clock.advance(const Duration(minutes: 1));
    c.sendFeedback('next minute');
    await c.tick();
    expect(messages(), hasLength(FeedbackRules.maxPerMinute + 1));
  });

  /* Scenario P7. */
  for (final how in ['before the answer', 'after a no', 'after an opt-out']) {
    test('without consent ($how) a message goes alone and nothing is written', () async {
      final c = testClient(temp, clock, transport, log, mode: HintDotMode.full)..start();
      if (how == 'after a no') {
        c
          ..setConsent(true)
          ..setConsent(false);
      } else if (how == 'after an opt-out') {
        c
          ..setConsent(true)
          ..setOptOut(true);
      }
      final queueFolder = Directory('${c.directory}${Platform.pathSeparator}queue');
      final queuedBefore = queueFolder.existsSync() ? queueFolder.listSync().length : 0;
      transport.answer = '{"success":true,"data":{"accepted":1,"rejected":0,"refused":[],"data_epoch":1765000000000}}';
      c
        ..addLogLine('a log line')
        ..sendFeedback('Crashes on start', category: HintDotFeedbackCategory.bug, props: {'level': 2});
      await c.tick();

      expect(transport.bodies, hasLength(1), reason: 'sent at once');
      expect(transport.events, hasLength(1), reason: 'nothing else is collected because of it');
      final message = transport.events.single;
      expect(message['text'], 'Crashes on start');
      expect(props(message), {'level': 2, 'category': 'bug'});
      for (final field in [
        'install_id', 'anon_id', 'session_id', 'seq', 'session_num', 'app_version', 'app_build', 'screen_name',
        'platform', 'engine', 'engine_version', 'log', //
      ]) {
        expect(message, isNot(contains(field)), reason: field);
      }
      expect(queueFolder.existsSync() ? queueFolder.listSync().length : 0, queuedBefore, reason: 'never on disk');
      if (how == 'before the answer') {
        expect(Directory(c.directory).existsSync(), isFalse, reason: 'nothing written at all');
      }
      final state = File('${c.directory}${Platform.pathSeparator}state.json');
      if (state.existsSync()) {
        expect(jsonDecode(state.readAsStringSync()), isNot(contains('data_epoch')), reason: "the answer's epoch is not kept");
      }
    });
  }

  /* Scenario P7: the user attaches the details. */
  test('without consent attached details add the version, build, platform, framework and log', () async {
    final c = testClient(temp, clock, transport, log, mode: HintDotMode.full)..start();
    c
      ..addLogLine('a log line')
      ..sendFeedback('Crashes on start', attachDetails: true);
    await c.tick();

    final message = transport.events.single;
    expect(message['app_version'], '1.0.0');
    expect(message['app_build'], '10');
    expect(message['platform'], 'android');
    expect(message['engine'], 'flutter');
    expect(message['engine_version'], '3.47.1');
    expect(message['log'], 'a log line');
    expect(message, isNot(contains('install_id')));
    expect(message, isNot(contains('session_id')));
  });

  /* Scenario P7: a failed send is retried while the app runs. */
  test('without consent a failed send is retried', () async {
    final c = testClient(temp, clock, transport, log, mode: HintDotMode.full)..start();
    transport.status = 0;
    c.sendFeedback('Crashes on start');
    await c.tick();

    transport.status = 200;
    clock.advance(const Duration(hours: 1));
    await c.tick();
    expect(transport.bodies, hasLength(2));
    expect(transport.events[1]['event_id'], transport.events[0]['event_id']);

    clock.advance(const Duration(hours: 1));
    await c.tick();
    expect(transport.bodies, hasLength(2), reason: 'sent once it was taken');
  });

  /* Scenario P8. */
  for (final (mode, id) in [(HintDotMode.full, 'install_id'), (HintDotMode.anonymous, 'anon_id')]) {
    test('in ${mode.name} mode a message carries the user and the session', () async {
      final c = await collecting(mode);
      c.sendFeedback('Nice app', category: HintDotFeedbackCategory.other);
      await c.tick();

      final start = transport.events.firstWhere((e) => e['name'] == 'session_start');
      final message = messages().last;
      expect(message[id], start[id]);
      expect(message['session_id'], start['session_id']);
      expect(message['app_version'], '1.0.0');
    });
  }

  /* Scenario P9. */
  test("a message takes the session's next number", () async {
    final c = testClient(temp, clock, transport, log, mode: HintDotMode.full)..start();
    c
      ..setConsent(true)
      ..sendFeedback('First')
      ..track('after')
      ..flush();
    await c.tick();

    expect([for (final e in transport.events) e['name']], ['session_start', 'first_launch', 'feedback', 'after']);
    expect([for (final e in transport.events) e['seq']], [0, 1, 2, 3]);
  });

  /* Scenario P7: a message the server refuses (4xx) or finds too large (413) is dropped, not tried for ever. */
  for (final (status, warning) in [(400, 'rejected'), (413, 'larger than the server accepts')]) {
    test('without consent a message answered $status is dropped', () async {
      final c = testClient(temp, clock, transport, log, mode: HintDotMode.full)..start();
      transport.status = status;
      c.sendFeedback('Crashes on start');
      await c.tick();

      clock.advance(const Duration(hours: 1));
      await c.tick();
      expect(transport.bodies, hasLength(1), reason: 'not sent again');
      expect(log.warnings, contains(contains(warning)));
    });
  }

  /* Scenario P7: an unknown key stops sending, and the held message is not dropped for it. */
  test('without consent an unknown key stops sending and keeps the message', () async {
    final c = testClient(temp, clock, transport, log, mode: HintDotMode.full)..start();
    transport.status = 401;
    c.sendFeedback('Crashes on start');
    await c.tick();

    clock.advance(const Duration(hours: 1));
    await c.tick();
    expect(transport.bodies, hasLength(1));
    expect(log.warnings, contains(contains('does not know this API key')));
    expect(log.warnings.where((w) => w.contains('dropped')), isEmpty);
  });

  /* Scenario P7: memory is capped, the oldest message goes first. */
  test('without consent more than fifty waiting messages drop the oldest', () async {
    final c = testClient(temp, clock, transport, log, mode: HintDotMode.full)..start();
    for (var i = 0; i <= Dispatcher.maxHeld; i++) {
      c.sendFeedback('message $i');
      clock.advance(const Duration(seconds: 15));
    }
    expect(log.warnings.where((w) => w.contains('oldest was dropped')), hasLength(1));

    /* One held message a request, one request a tick. */
    for (var i = 0; i < Dispatcher.maxHeld + 5; i++) {
      await c.tick();
    }
    final texts = [for (final e in transport.events) e['text']];
    expect(texts, hasLength(Dispatcher.maxHeld));
    expect(texts.first, 'message 1');
    expect(texts.last, 'message ${Dispatcher.maxHeld}');
  });

  /* Scenario P7: a message held before a yes goes first and alone, the yes's session right after it. */
  test('a message held before a yes goes alone before the queue', () async {
    final c = testClient(temp, clock, transport, log, mode: HintDotMode.full)..start();
    c
      ..sendFeedback('Written before the yes')
      ..setConsent(true);
    await c.tick();
    await c.tick();

    final held = (transport.bodies[0]['events'] as List).cast<Map<String, Object?>>();
    expect([for (final e in held) e['text']], ['Written before the yes']);
    expect(held.single, isNot(contains('install_id')), reason: 'sent as it was written: without consent');
    final queued = (transport.bodies[1]['events'] as List).cast<Map<String, Object?>>();
    expect([for (final e in queued) e['name']], contains('session_start'), reason: 'not left for the interval');
  });

  /* Scenario P7: a "no" or an opt-out clears the queue, not a message the user asked to send. */
  for (final how in ['a no', 'an opt-out']) {
    test('a held message outlives a later $how', () async {
      final c = testClient(temp, clock, transport, log, mode: HintDotMode.full)..start();
      c
        ..sendFeedback('Written before the answer')
        ..setConsent(true);
      if (how == 'a no') {
        c.setConsent(false);
      } else {
        c.setOptOut(true);
      }
      await c.tick();
      expect([for (final e in transport.events) e['text']], ['Written before the answer']);
    });
  }

  /* Scenario P1: a launch in the background holds the message until the app first comes to the front. */
  test('a message sent before the app first comes to the front goes in its first session', () async {
    final c = testClient(temp, clock, transport, log)..start(active: false);
    c.sendFeedback('Written in the background');
    await c.tick();
    expect(transport.events, isEmpty);

    await c.setActive(true);
    c.flush();
    await c.tick();
    expect([for (final e in transport.events) e['name']], ['session_start', 'feedback']);
    expect(messages().single['session_id'], transport.events.first['session_id']);
  });

  /* Scenario P4: the category takes one of the 30 places. */
  test('thirty properties fit without a category but not beside one', () async {
    final c = await collecting();
    final full = {for (var i = 0; i < EventRules.maxProps; i++) 'p$i': i};
    c
      ..sendFeedback('Without a category', props: full)
      ..sendFeedback('With a category', category: HintDotFeedbackCategory.bug, props: full);
    await c.tick();

    expect(props(messages()[0]), hasLength(EventRules.maxProps));
    expect(props(messages()[1]), {'category': 'bug'});
    expect(log.warnings, contains(contains('beside its category')));
  });

  /* Scenario P6: a clock set back does not keep the limit closed. */
  test('a clock set back forgets the messages after it', () async {
    final c = await collecting();
    for (var i = 0; i < FeedbackRules.maxPerMinute; i++) {
      c.sendFeedback('message $i');
    }
    clock.advance(const Duration(hours: -1));
    c
      ..sendFeedback('after the clock moved back')
      ..flush();
    await c.tick();
    expect(messages(), hasLength(FeedbackRules.maxPerMinute + 1));
    expect(log.warnings.where((w) => w.contains('in a minute')), isEmpty);
  });

  /* Scenario P1: the queue's size cap never drops a message. */
  test('a full queue keeps a message', () {
    expect(EventQueue.isEssential(FeedbackRules.eventName), isTrue);
    const message = '{"name":"feedback","n":0}';
    const ordinary = '{"name":"shop_open","n":1}';
    final q = EventQueue('${temp.path}${Platform.pathSeparator}queue', clock, log, seeded(),
        maxBytes: message.length + 1 + ordinary.length + 1);
    q
      ..append(message, essential: true)
      ..append(ordinary, essential: false)
      ..seal();
    clock.advance(const Duration(seconds: 1));
    q
      ..append('{"name":"shop_open","n":2}', essential: false)
      ..seal();
    final kept = <String>[];
    for (var file = q.oldest(); file != null; file = q.oldest()) {
      kept.addAll(file.lines);
      q.delete(file);
    }
    expect(kept, [message, '{"name":"shop_open","n":2}'], reason: 'the ordinary event made room, the message stayed');
  });

  test('a tracked feedback event carries no text, so the server keeps it in the reports', () async {
    final c = await collecting();
    c
      ..track(FeedbackRules.eventName)
      ..flush();
    await c.tick();
    expect(messages().last, isNot(contains('text')));
  });

  /*
   * Scenario P5: every absolute path is cut to its file name, wherever it is mounted. A URL keeps its address without
   * the query and fragment, a file URL is cut as a path. Relative paths, dates and ratios stay. The same table is in
   * the C# and JS SDKs.
   */
  for (final (line, kept) in [
    ('/media/alice/backup/game/save.dat', 'save.dat'),
    ('/run/media/alice/SD/game/save.dat', 'save.dat'),
    ('/root/game/save.dat', 'save.dat'),
    ('/opt/games/alice/save.dat', 'save.dat'),
    ('/storage/emulated/0/Android/data/com.game/files/save.dat', 'save.dat'),
    ('/data/user/0/com.game/files/save.dat', 'save.dat'),
    ('/var/mobile/Containers/Data/Application/A1B2/Documents/save.dat', 'save.dat'),
    ('save to /Users/jane/Library/save.json', 'save to save.json'),
    ("open '/mnt/data/alice/save.dat'", "open 'save.dat'"),
    ('at foo (/home/alice/game/main.js:12:5)', 'at foo (main.js:12:5)'),
    (r'loaded C:\Users\Jane Doe\Games\a b\Game.dll now', 'loaded Game.dll now'),
    ('D:/Games/alice/save.dat failed', 'save.dat failed'),
    (r'\\nas\alice\game\save.dat', 'save.dat'),
    ('loaded https://cdn.example.com/assets/level1.json ok', 'loaded https://cdn.example.com/assets/level1.json ok'),
    ('GET http://localhost:8080/api/v1/events failed', 'GET http://localhost:8080/api/v1/events failed'),
    ('url(https://x.com/a/b.png)', 'url(https://x.com/a/b.png)'),
    ('https://api.example.com/v1/save?token=abc123#top done', 'https://api.example.com/v1/save done'),
    ('file:///home/alice/game/index.html', 'index.html'),
    ('file:///C:/Users/alice/game/index.html?x=1', 'index.html'),
    ('GET /api/v1/events 404', 'GET events 404'),
    ('relative assets/levels/1.json and ../levels/2.json', 'relative assets/levels/1.json and ../levels/2.json'),
    ('date 12/18/2026, ratio 1/2, and/or', 'date 12/18/2026, ratio 1/2, and/or'),
    ('the root / and /tmp alone, //comment', 'the root / and /tmp alone, //comment'),
    ('no path here: 12:30', 'no path here: 12:30'),
    ('https://[::1]:5173/api?token=demo', 'https://[::1]:5173/api'),
    ('https://example.com/api?filter[]=a&token=demo', 'https://example.com/api'),
    ('url(https://x.test/a?token=demo),next()', 'url(https://x.test/a),next()'),
    ('https://x.test/a?filter=)&token=demo', 'https://x.test/a'),
    ('https://x.test/a?filter=]&token=demo', 'https://x.test/a'),
    ('(see https://x.com/a?token=1)', '(see https://x.com/a)'),
    ("open 'https://x.com/a?t=1' now", "open 'https://x.com/a' now"),
    ("https://x.com/a?filter='x'&token=1 done", 'https://x.com/a done'),
    ('fetch https://x.com/a?t=1 from /home/alice/x.txt', 'fetch https://x.com/a from x.txt'),
    ('copy /home/alice/source.txt to /mnt/backup/dest.txt', 'copy source.txt to dest.txt'),
    (r'copy C:\a\src.txt to D:\b\dest.txt', 'copy src.txt to dest.txt'),
    ('/mnt/save:alice/slot.dat', 'slot.dat'),
    ('/Volumes/Untitled 1/game/save.dat', 'save.dat'),
  ]) {
    test('every absolute path is cut and URLs lose only their query: $line', () {
      expect(FeedbackRules.scrubPaths(line), kept);
    });
  }

  /* Scenario P5: the buffer. */
  test('the log tail keeps the newest lines and the end of a long one', () {
    final tail = LogTail()
      ..add('')
      ..add('old')
      ..add('${'x' * (LogTail.maxLength + 10)}end');
    expect(tail.text, hasLength(LogTail.maxLength));
    expect(tail.text, endsWith('end'));
    expect(tail.text, isNot(contains('old')));

    tail.add('new');
    expect(tail.text, 'new', reason: 'a full line and the next one do not fit together');
    tail.clear();
    expect(tail.text, isEmpty);
  });
}
