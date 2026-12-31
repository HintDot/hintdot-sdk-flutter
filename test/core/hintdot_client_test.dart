import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hintdot_flutter/src/core/event_queue.dart';
import 'package:hintdot_flutter/src/core/feedback.dart';
import 'package:hintdot_flutter/src/core/hintdot_client.dart';
import 'package:hintdot_flutter/src/core/hintdot_config.dart';
import 'package:hintdot_flutter/src/core/hintdot_event.dart';
import 'package:hintdot_flutter/src/core/host.dart';
import 'package:hintdot_flutter/src/core/state_store.dart';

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

  HintDotClient client(
          {HintDotMode mode = HintDotMode.anonymous,
          String version = '1.0.0',
          String build = '10',
          bool reportErrors = true,
          String? dataDirectory}) =>
      testClient(temp, clock, transport, log,
          mode: mode, version: version, build: build, reportErrors: reportErrors, dataDirectory: dataDirectory);

  /* Sends everything queued and returns every event the server got, in order. */
  Future<List<Map<String, Object?>>> sent(HintDotClient c, {int rounds = 10}) async {
    for (var i = 0; i < rounds && c.queue.count() > 0; i++) {
      c.flush();
      await c.tick();
    }
    return transport.events;
  }

  List<String?> names(List<Map<String, Object?>> events) => [for (final e in events) e['name'] as String?];

  Map<String, Object?> props(Map<String, Object?> e) => (e['props'] as Map).cast<String, Object?>();

  test('anonymous mode starts a session at once with the device and the app on every event', () async {
    final c = client()..start();
    c.track('item_bought', {'item': 'sword', 'price': 120});
    final events = await sent(c);
    expect(names(events), ['session_start', 'item_bought']);
    expect(props(events.first), {'device_model': 'Pixel 9', 'device_type': 'mobile'});
    expect(events.last, containsPair('app_build', '10'));
    expect(events.last, containsPair('platform', 'android'));
    expect(events.last, containsPair('engine', 'flutter'));
    expect(events.last, isNot(contains('install_id')));
    expect(events.last['seq'], 1);
    expect(transport.bodies.first['sdk'], 'flutter/0.1.0');
  });

  /* Scenario C1. */
  test('full mode collects nothing before the yes, and the yes starts the session with an install id', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.track('before');
    clock.advance(const Duration(minutes: 2));
    await c.tick();
    expect(c.consent, HintDotConsent.unknown);
    expect(c.queue.count(), 0, reason: 'nothing queued before the answer');
    expect(transport.bodies, isEmpty, reason: 'nothing sent');
    expect(File('${c.directory}/state.json').existsSync(), isFalse, reason: 'nothing on disk');

    final yes = clock.utcNow;
    c.setConsent(true);
    c.track('after');
    final events = await sent(c);
    expect(names(events), ['session_start', 'first_launch', 'after'], reason: 'nothing from before the answer');
    expect(events.first['client_timestamp'], HintDotEvent.iso(yes), reason: 'the session starts at the yes');
    final id = events.first['install_id'];
    expect(id, isA<String>());
    expect(events.map((e) => e['install_id']), everyElement(id));
    expect(events.any((e) => e.containsKey('anon_id')), isFalse);
    expect(events.map((e) => e['session_num']), everyElement(1));
    expect(events.map((e) => e['session_id']).toSet(), hasLength(1), reason: 'one session');
    expect(events.map((e) => e['seq']), [0, 1, 2]);
  });

  /* Scenario C1: the next launch keeps the id and counts its sessions. */
  test('a yes is kept by the next launch', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.setConsent(true);
    final id = (await sent(c)).last['install_id'];
    c.quit();
    final next = client(mode: HintDotMode.full)..start();
    final start = (await sent(next)).lastWhere((e) => e['name'] == 'session_start');
    expect(start['install_id'], id);
    expect(start['session_num'], 2);
    expect(names(transport.events).where((n) => n == 'first_launch'), hasLength(1));
  });

  /* Scenario C7. */
  test('an anonymous id lasts the UTC week and the next launch keeps it', () async {
    clock.utcNow = DateTime.utc(2026, 11, 29, 23); // a Sunday
    final first = client()..start();
    first.track('a');
    final sunday = (await sent(first)).last['anon_id'] as String?;
    expect(sunday, isNotNull);
    expect(transport.events.map((e) => e['anon_id']), everyElement(sunday));
    first.quit();

    final next = client()..start();
    expect((await sent(next)).last['anon_id'], sunday, reason: 'kept by the next launch');

    clock.advance(const Duration(hours: 1)); // Monday 00:00 UTC
    next.track('b');
    final monday = (await sent(next)).last['anon_id'];
    expect(monday, isNot(sunday), reason: 'a new week, a new id');

    clock.utcNow = DateTime.utc(2026, 11, 29, 12);
    next.track('c');
    expect((await sent(next)).last['anon_id'], monday, reason: 'a clock set back keeps the current id');
  });

  /* Scenario C8. */
  test('an opt-out deletes the anonymous id', () async {
    final c = client()..start();
    final before = (await sent(c)).last['anon_id'] as String?;
    expect(before, isNotNull);
    c.setOptOut(true);
    expect(File('${c.directory}/state.json').readAsStringSync(), isNot(contains(before)));
    c.setOptOut(false);
    c.track('c');
    expect((await sent(c)).last['anon_id'], isNot(before), reason: 'a new one, never the old one back');
  });

  /* Scenario C3. */
  test('a withdrawal deletes the id and its events and stops collecting', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.setConsent(true);
    c.track('a');
    expect(c.queue.count(), greaterThan(0));
    c.setConsent(false);
    c.track('b');
    clock.advance(const Duration(minutes: 2));
    await c.tick();
    c.quit();
    expect(c.queue.count(), 0, reason: 'the queue went with the id, no session_end, nothing new');
    expect(transport.bodies, isEmpty);
    expect(File('${c.directory}/state.json').readAsStringSync(), allOf(contains('denied'), isNot(contains('install_id":"'))));

    final next = client(mode: HintDotMode.full)..start();
    next.track('c');
    await next.tick();
    expect(next.consent, HintDotConsent.denied);
    expect(next.queue.count(), 0, reason: 'the next launch collects nothing either');
    expect(transport.bodies, isEmpty);
  });

  /* Scenario C3: a "no" before any answer sends nothing. */
  test('a no before any yes sends nothing', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.track('a');
    c.setConsent(false);
    c.track('b');
    clock.advance(const Duration(minutes: 2));
    await c.tick();
    c.quit();
    expect(c.queue.count(), 0);
    expect(transport.bodies, isEmpty);
    expect(c.consent, HintDotConsent.denied);
  });

  /*
   * Scenario C11: the process dies after the new id and session count are stored and first_launch is
   * queued, before the state that says so. The state put back is the one the SDK wrote at that point.
   */
  test('a first_launch repeated after a kill is in session two', () async {
    final killed = client(mode: HintDotMode.full)..start();
    killed.setConsent(false);
    final file = File('${killed.directory}/state.json');
    String? stored;
    clock.onRead = () {
      final state = file.readAsStringSync();
      if ((jsonDecode(state) as Map)['install_id'] != null) {
        stored ??= state;
      }
    };
    killed.setConsent(true);
    clock.onRead = null;
    expect(stored, isNotNull, reason: 'the id is stored before first_launch is queued');
    expect((jsonDecode(stored!) as Map)['first_launch_sent'], isFalse);
    expect(names(await sent(killed)), ['session_start', 'first_launch']);
    file.writeAsStringSync(stored!);
    clock.advance(const Duration(minutes: 3));

    final next = client(mode: HintDotMode.full)..start();
    final events = await sent(next);
    List<Object?> numbers(String name) =>
        [for (final e in events.where((e) => e['name'] == name)) e['session_num']];
    expect(events.map((e) => e['install_id']).toSet(), hasLength(1), reason: 'the same install');
    expect(numbers('first_launch'), [1, 2]);
    expect(numbers('session_start'), [1, 2], reason: 'one first session');
  });

  /* Scenario C9. */
  test('quitting before the answer leaves nothing and the next launch waits again', () async {
    final first = client(mode: HintDotMode.full)..start();
    first.track('a');
    first.quit();
    expect(first.queue.count(), 0);
    expect(File('${first.directory}/state.json').existsSync(), isFalse);

    final next = client(mode: HintDotMode.full)..start();
    next.setConsent(true);
    final events = await sent(next);
    expect(names(events), ['session_start', 'first_launch'], reason: 'no recovered session from the first run');
    expect(events.map((e) => e['session_num']), everyElement(1));
  });

  /* Scenario C6. */
  test('an opt-out deletes everything and later launches stay silent', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.setConsent(true);
    c.track('a');
    c.setOptOut(true);
    c.track('b');
    c.screenView('home');
    c.reportError('StateError', 'x', '');
    c.setConsent(true);
    clock.advance(const Duration(minutes: 2));
    await c.tick();
    await c.setActive(false);
    expect(c.optedOut, isTrue);
    expect(c.queue.count(), 0, reason: 'no session_end either');
    expect(c.consent, HintDotConsent.unknown, reason: 'the answer went, and a yes was ignored');
    expect(transport.bodies, isEmpty);
    c.quit();
    final next = client(mode: HintDotMode.full)..start();
    next.track('c');
    await next.tick();
    expect(next.optedOut, isTrue);
    expect(next.queue.count(), 0);
    expect(transport.bodies, isEmpty);
  });

  /* Scenario C6: opting back in. */
  test('opting back in starts a new session as a first launch', () async {
    final a = client()..start();
    a.setOptOut(true);
    a.setOptOut(false);
    a.track('a');
    final events = await sent(a);
    expect(names(events), ['session_start', 'a']);
    expect(events.any((e) => e.containsKey('install_id')), isFalse);
    a.quit();

    final other = TempDir();
    addTearDown(other.dispose);
    final f = client(mode: HintDotMode.full, dataDirectory: other.path)..start();
    f.setConsent(true);
    f.setOptOut(true);
    f.setOptOut(false);
    f.track('a');
    expect(f.consent, HintDotConsent.unknown, reason: 'the dialog may be shown again');
    expect(f.queue.count(), 0, reason: 'full mode waits for the answer again');
    f.quit();
    final next = client(mode: HintDotMode.full, dataDirectory: other.path)..start();
    expect(next.optedOut, isFalse, reason: 'opting back in is kept by the next launch');
  });

  test('a bad name is a warning, not an event', () {
    final c = client()..start();
    c.track('bad name!');
    expect(log.warnings.single, contains('invalid'));
  });

  test('a screen is viewed once per change, with the time spent on the screen left', () async {
    final c = client()..start();
    c.screenView('home');
    clock.advance(const Duration(seconds: 4));
    await c.tick();
    c.screenView('home');
    c.screenView('settings');
    clock.advance(const Duration(seconds: 2));
    c.screenView('home');
    c.track('item_bought');
    final events = (await sent(c)).where((e) => e['name'] != 'heartbeat').toList();
    expect(names(events), ['session_start', 'screen_view', 'screen_view', 'screen_view', 'item_bought']);
    expect(events[1]['screen_name'], 'home');
    expect(props(events[1]), isEmpty);
    expect(props(events[2]), {'previous_screen': 'home', 'previous_engaged_ms': 4000});
    expect(props(events[3]), {'previous_screen': 'settings', 'previous_engaged_ms': 2000});
    expect(events[4]['screen_name'], 'home', reason: 'every event says where it happened');
  });

  test('30 minutes in the background end the session; the screen opens the next one', () async {
    final c = client()..start();
    c.screenView('home');
    clock.advance(const Duration(seconds: 5));
    await c.setActive(false);
    clock.advance(const Duration(minutes: 31));
    await c.setActive(true);
    final events = (await sent(c)).where((e) => e['name'] != 'heartbeat').toList();
    expect(names(events), ['session_start', 'screen_view', 'session_end', 'session_start', 'screen_view']);
    expect(props(events[2]), {'duration_ms': 5000, 'engaged_ms': 5000, 'reason': 'timeout'});
    expect(events[3]['session_id'], isNot(events[0]['session_id']));
    expect(events[4]['screen_name'], 'home');
  });

  test('going to the background sends at once with focused false', () async {
    final c = client()..start();
    await c.setActive(false);
    expect(transport.events.map((e) => e['name']), contains('heartbeat'));
    expect(props(transport.events.last), {'focused': false, 'engaged_ms': 0});
  });

  /* Scenario S8: a session whose end never arrives still has its foreground time. */
  test('a heartbeat carries the foreground time so far, background left out', () async {
    final c = client()..start();
    clock.advance(const Duration(seconds: 20));
    await c.setActive(false);
    clock.advance(const Duration(minutes: 10));
    await c.setActive(true);
    clock.advance(const Duration(seconds: 15));
    await sent(c);
    clock.advance(HintDotClient.heartbeatInterval);
    await c.tick();
    final beats = transport.events.where((e) => e['name'] == 'heartbeat').map(props).toList();
    expect(beats, [
      {'focused': false, 'engaged_ms': 20000},
      {'focused': true, 'engaged_ms': 20000},
      {'focused': true, 'engaged_ms': 65000},
    ]);
  });

  test('a session the OS killed is ended on the next launch where it was last saved', () async {
    final c = client()..start();
    clock.advance(const Duration(seconds: 12));
    await c.tick();
    /* Killed: no quit. */
    clock.advance(const Duration(hours: 2));
    final next = client()..start();
    final events = await sent(next);
    final end = events.firstWhere((e) => e['name'] == 'session_end');
    expect(props(end), {'duration_ms': 12000, 'engaged_ms': 12000, 'reason': 'recovered', 'cause': 'unknown'});
  });

  /* Scenario S4: the recovered end keeps its session's number, the next session gets the next one. */
  test('a killed session keeps its number and the next launch is session two', () async {
    final killed = client(mode: HintDotMode.full)..start();
    killed.setConsent(true);
    clock.advance(const Duration(hours: 2));
    final next = client(mode: HintDotMode.full)..start();
    final events = await sent(next);
    final end = events.singleWhere((e) => e['name'] == 'session_end');
    final start = events.lastWhere((e) => e['name'] == 'session_start');
    expect(props(end)['reason'], 'recovered');
    expect(end['session_num'], 1);
    expect(start['session_num'], 2);
    expect(start['session_id'], isNot(end['session_id']));
    expect(start['install_id'], allOf(isNotNull, end['install_id']));
  });

  /* Scenario U1, U2. */
  test('a new version or build is an app_update that says what changed', () async {
    client().start();
    final rebuilt = client(version: '1.0.0', build: '11')..start();
    await sent(rebuilt);
    final updated = client(version: '1.1.0', build: '11')..start();
    final updates = [for (final e in await sent(updated)) if (e['name'] == 'app_update') props(e)];
    expect(updates, [
      {'previous_version': '1.0.0', 'previous_build': '10', 'changed': 'rebuild'},
      {'previous_version': '1.0.0', 'previous_build': '11', 'changed': 'version'},
    ]);
  });

  test('an error carries its stack and frames, once per frame per session', () async {
    final c = client()..start();
    const stack = '#0      List.first (dart:core-patch/growable_array.dart:343:5)\n'
        '#1      CartPage.build (package:my_app/cart_page.dart:18:7)';
    c.reportError('StateError', 'Bad state: No element', stack);
    c.reportError('StateError', 'Bad state: No element', stack);
    final errors = (await sent(c)).where((e) => e['name'] == 'error').toList();
    expect(errors, hasLength(1));
    expect(errors.single['stack'], stack);
    expect((errors.single['frames'] as List).last,
        {'function': 'CartPage.build', 'module': 'package:my_app/cart_page.dart', 'file': 'cart_page.dart',
          'line': 18, 'column': 7, 'in_app': true});
    expect(props(errors.single), {'message': 'Bad state: No element', 'type': 'StateError'});
  });

  test('an active session with nothing to say sends a heartbeat', () async {
    final c = client()..start();
    await sent(c);
    clock.advance(HintDotClient.heartbeatInterval);
    await c.tick();
    expect(props(transport.events.last), {'focused': true, 'engaged_ms': HintDotClient.heartbeatInterval.inMilliseconds});
  });

  test('the data folder is per key and the constructor checks its arguments', () {
    expect(HintDotClient.keyHash('key'), hasLength(16));
    expect(HintDotClient.keyHash('key'), isNot(HintDotClient.keyHash('other')));
    expect(() => HintDotClient(const HintDotConfig(apiKey: '', endpoint: 'x'), HintDotHost(transport: transport, dataDirectory: 'd')),
        throwsArgumentError);
  });

  test('an unreadable state file is reset with a warning', () {
    client().start();
    File('${temp.path}/hintdot/${HintDotClient.keyHash('key')}/state.json').writeAsStringSync('{not json');
    final next = client()..start();
    expect(next.consent, HintDotConsent.unknown);
    expect(log.warnings, contains(contains('unreadable')));
  });

  test('a screen name past the limit is cut with a warning; an empty one is ignored', () async {
    final c = client()..start();
    c.screenView('   ');
    c.screenView('s' * 200);
    final view = (await sent(c)).singleWhere((e) => e['name'] == 'screen_view');
    expect(view['screen_name'], 's' * 128);
    expect(log.warnings.single, contains('longer than 128'));
  });

  /* Scenario C4. */
  test('consent given again after a refusal starts a new install', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.setConsent(true);
    final first = (await sent(c)).last['install_id'];
    c.setConsent(false);
    c.setConsent(true);
    c.track('back');
    final again = (await sent(c)).last;
    expect(again['name'], 'back');
    expect(again['install_id'], isNot(first));
    expect(names(transport.events).where((n) => n == 'first_launch'), hasLength(2),
        reason: 'the refusal forgot the install');
  });

  /* Scenario V3: a refusal, then a yes. */
  test('a yes after a refusal opens the session on the screen on display', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.screenView('/old');
    c.setConsent(false);
    c.screenView('/current');
    expect(c.screen, '/current');
    c.setConsent(true);
    final events = await sent(c);
    expect(names(events), ['session_start', 'screen_view', 'first_launch']);
    expect(events.map((e) => e['screen_name']), everyElement('/current'));
    expect(props(events[1]), isEmpty, reason: 'nothing was collected on the screens before');
  });

  /* Scenario V3: a refusal stored by an earlier launch. */
  test('a yes on a launch after a refusal opens the session on the screen on display', () async {
    client(mode: HintDotMode.full)
      ..start()
      ..setConsent(false)
      ..quit();
    final next = client(mode: HintDotMode.full)..start();
    next.screenView('/current');
    next.setConsent(true);
    final events = await sent(next);
    expect(names(events), ['session_start', 'screen_view', 'first_launch']);
    expect(events.map((e) => e['screen_name']), everyElement('/current'));
  });

  /* Scenario V3: an opt-out, then opting back in. */
  test('opting back in opens the session on the screen on display', () async {
    final c = client()..start();
    c.screenView('/old');
    c.setOptOut(true);
    c.screenView('/current');
    c.setOptOut(false);
    final events = await sent(c);
    expect(names(events), ['session_start', 'screen_view'], reason: 'the opt-out dropped what came before');
    expect(events.map((e) => e['screen_name']), everyElement('/current'));
  });

  test('anonymous consent keeps the open session', () async {
    final c = client()..start();
    c.setConsent(true);
    c.track('a');
    expect(names(await sent(c)), ['session_start', 'a']);
  });

  test('quit ends the session and later calls are ignored', () async {
    final c = client()..start();
    clock.advance(const Duration(seconds: 3));
    c.quit();
    c.track('after');
    c.quit();
    final next = client()..start();
    final events = await sent(next);
    final ends = events.where((e) => e['name'] == 'session_end').toList();
    expect(ends, hasLength(1), reason: 'nothing left to recover');
    expect(props(ends.single), {'duration_ms': 3000, 'engaged_ms': 3000, 'reason': 'quit'});
    expect(names(events), isNot(contains('after')));
  });

  test('a short trip to the background keeps the session and counts only the time in front', () async {
    final c = client()..start();
    clock.advance(const Duration(seconds: 10));
    await c.setActive(false);
    clock.advance(const Duration(minutes: 5));
    await c.setActive(true);
    clock.advance(const Duration(seconds: 2));
    c.quit();
    final events = await sent(client()..start());
    final end = events.firstWhere((e) => e['name'] == 'session_end');
    expect(props(end), {'duration_ms': 312000, 'engaged_ms': 12000, 'reason': 'quit'});
    expect(names(events).where((n) => n == 'session_start'), hasLength(2), reason: 'this launch and the next');
  });

  /* Scenario S9: ticks a fraction of a millisecond apart from whole ones. */
  test('engaged time keeps the fractions of a millisecond between ticks', () async {
    final c = client()..start();
    for (var i = 0; i < 60; i++) {
      clock.advance(const Duration(microseconds: 16667));
      await c.tick();
    }
    c.quit();
    final events = await sent(client()..start());
    final end = events.firstWhere((e) => e['name'] == 'session_end');
    expect(props(end), {'duration_ms': 1000, 'engaged_ms': 1000, 'reason': 'quit'});
  });

  /* Scenario A5. */
  test('a launch in the background opens the session when the app first comes to the front', () async {
    final killed = client()..start();
    clock.advance(const Duration(seconds: 12));
    await killed.tick();
    clock.advance(const Duration(hours: 2));
    transport.bodies.clear();

    /* A silent push: the process runs in the background for 40 seconds. */
    final c = client()..start(active: false);
    c.screenView('inbox');
    c.track('synced');
    c.reportError('StateError', 'Bad state', '');
    clock.advance(const Duration(seconds: 40));
    await c.tick();
    expect(c.queue.count(), 0, reason: 'nothing queued in the background');
    expect(transport.bodies, isEmpty, reason: 'nothing sent in the background');

    await c.setActive(true);
    clock.advance(const Duration(seconds: 10));
    c.quit();
    final events = (await sent(client()..start())).where((e) => e['name'] != 'heartbeat').toList();
    expect(names(events).take(6), ['session_end', 'session_start', 'screen_view', 'synced', 'error', 'session_end']);
    expect(props(events[0]), containsPair('reason', 'recovered'), reason: 'the last run, ended at the front');
    expect(events[2]['screen_name'], 'inbox');
    expect(props(events[5]), {'duration_ms': 10000, 'engaged_ms': 10000, 'reason': 'quit'},
        reason: 'the time in the background is in neither');
  });

  /* Scenario A5. */
  test('a launch that never comes to the front sends nothing, not even what it tracked', () async {
    final c = client()..start(active: false);
    c.track('synced');
    clock.advance(const Duration(seconds: 30));
    c.quit();
    final events = await sent(client()..start());
    expect(names(events), ['session_start']);
  });

  /* Scenario A6. */
  test('a yes given in the background opens the session and first_launch at the front', () async {
    final c = client(mode: HintDotMode.full)..start(active: false);
    c.setConsent(true);
    expect(c.consent, HintDotConsent.granted);
    expect(c.queue.count(), 0);
    await c.setActive(true);
    final events = await sent(c);
    expect(names(events), ['session_start', 'first_launch']);
    expect(events.map((e) => e['session_num']), everyElement(1));
  });

  /* Scenario A6. */
  test('opting back in while in the background opens the session at the front', () async {
    final c = client()..start();
    c.setOptOut(true);
    await c.setActive(false);
    c.setOptOut(false);
    expect(c.queue.count(), 0, reason: 'still in the background');
    await c.setActive(true);
    expect(names(await sent(c)), ['session_start']);
  });

  List<List<Object?>> repeats(List<Map<String, Object?>> events) => [
        for (final e in events)
          if (e['name'] == HintDotClient.errorRepeatEvent) [e['error_event_id'], e['repeats']]
      ];

  /* Scenario E14. */
  test('an error that comes again is counted once a minute, as the total of the session', () async {
    final c = client()..start();
    c.reportError('RangeError', 'once', '');
    for (var frame = 0; frame < 200; frame++) {
      c.reportError('StateError', 'boom', '');
    }
    final last = clock.utcNow;
    expect(repeats(await sent(c)), isEmpty, reason: 'not before the minute');

    clock.advance(HintDotClient.repeatInterval);
    await c.tick();
    final events = await sent(c);
    final error = events.firstWhere((e) => e['name'] == 'error' && props(e)['type'] == 'StateError')['event_id'];
    expect(repeats(events), [
      [error, 199]
    ]);
    expect(events.firstWhere((e) => e['name'] == HintDotClient.errorRepeatEvent)['client_timestamp'],
        HintDotEvent.iso(last));

    clock.advance(HintDotClient.repeatInterval);
    await c.tick();
    expect(repeats(await sent(c)), hasLength(1), reason: 'nothing came again');

    c.reportError('StateError', 'boom', '');
    clock.advance(HintDotClient.repeatInterval);
    await c.tick();
    expect(repeats(await sent(c)).last, [error, 200]);
  });

  /* Scenario E15. */
  test('a known error is counted past the cap', () async {
    final c = client()..start();
    for (var i = 0; i < 60; i++) {
      c.reportError('Error$i', 'boom', '');
    }
    c.reportError('Error0', 'boom', '');
    c.reportError('Error59', 'boom', '');
    c.quit();
    final events = [
      for (final file in Directory('${c.directory}/queue').listSync().whereType<File>())
        for (final line in file.readAsLinesSync()) (jsonDecode(line) as Map).cast<String, Object?>()
    ];
    expect(repeats(events), [
      [events.firstWhere((e) => e['name'] == 'error')['event_id'], 1]
    ]);
  });

  /* Scenarios E16 and E17. */
  test('the count goes when the app leaves the front and before the end, without a number of its own', () async {
    final c = client()..start();
    c.reportError('StateError', 'boom', '');
    c.reportError('StateError', 'boom', '');
    await c.setActive(false);
    expect(repeats(await sent(c)).map((r) => r[1]), [1]);

    c.reportError('StateError', 'boom', '');
    clock.advance(const Duration(minutes: 31));
    await c.setActive(true);
    final events = await sent(c);
    expect(repeats(events).map((r) => r[1]), [1, 2]);
    final end = names(events).indexOf('session_end');
    expect(events[end - 1]['name'], HintDotClient.errorRepeatEvent);
    final numbers = [
      for (final e in events.take(end + 1))
        if (e['name'] != HintDotClient.errorRepeatEvent) e['seq']
    ];
    expect(numbers, List.generate(numbers.length, (i) => i));
  });

  /* Scenario E17. */
  test('the count puts no heartbeat off', () async {
    final c = client()..start();
    c.reportError('StateError', 'boom', '');
    for (var second = 0; second < 95; second++) {
      clock.advance(const Duration(seconds: 1));
      c.reportError('StateError', 'boom', '');
      await c.tick();
    }
    final events = await sent(c);
    expect(repeats(events), hasLength(1));
    expect(names(events).where((n) => n == 'heartbeat'), hasLength(3));
  });

  /* Scenario E18. */
  test('a no drops the count with everything else', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.setConsent(true);
    c.reportError('StateError', 'boom', '');
    c.reportError('StateError', 'boom', '');
    c.setConsent(false);
    clock.advance(HintDotClient.repeatInterval);
    await c.tick();
    await c.setActive(false);
    expect(c.queue.count(), 0);
  });

  test('more than fifty distinct errors in a session are capped', () async {
    final c = client()..start();
    for (var i = 0; i < 60; i++) {
      c.reportError('Error$i', 'boom', '');
    }
    final errors = (await sent(c)).where((e) => e['name'] == 'error');
    expect(errors, hasLength(50));
  });

  test('a batch the server refuses for good is dropped with a warning', () async {
    final c = client()..start();
    transport.status = 400;
    await sent(c);
    expect(c.queue.count(), 0);
    expect(log.warnings, contains(contains('HTTP 400')));
  });

  /* Scenario N11. */
  test('refused events in the answer are logged', () async {
    final c = client()..start();
    transport.status = 202;
    transport.answer = '{"success":true,"data":{"accepted":0,"rejected":1,'
        '"refused":[{"index":0,"reason":"bad_name","field":""}]}}';
    final events = await sent(c);
    expect(c.queue.count(), 0);
    final first = events.first['name'];
    expect(log.warnings, contains(allOf(contains('"$first"'), contains('bad_name'))));
  });

  /* Scenario N11. */
  test('an answer without refused events logs nothing', () async {
    final c = client()..start();
    transport.status = 202;
    transport.answer = 'not json';
    await sent(c);
    transport.answer = '{"success":true,"data":{"accepted":1,"rejected":0}}';
    c.track('level_start');
    await sent(c);
    expect(c.queue.count(), 0);
    expect(log.warnings.where((w) => w.contains('refused')), isEmpty);
  });

  /* Scenario E5. */
  test('errors can be switched off', () async {
    final c = client(reportErrors: false)..start();
    c.reportError('StateError', 'boom', '#0      main (package:app/main.dart:3:5)');
    expect(names(await sent(c)), isNot(contains('error')));
  });

  /* Scenario S6. */
  test('full mode sends no heartbeat before the player answers', () async {
    final c = client(mode: HintDotMode.full)..start();
    clock.advance(HintDotClient.heartbeatInterval);
    await c.tick();
    expect(transport.bodies, isEmpty);
    c.setConsent(true);
    expect(names(await sent(c)), ['session_start', 'first_launch'], reason: 'no session before the answer');
  });

  /* Scenario N14: going to the background during a request sends right after its answer. */
  test('going to the background during a request sends right after the answer', () async {
    final c = client()..start();
    transport.hold = Completer<void>();
    final first = c.tick();
    expect(transport.bodies, hasLength(1), reason: 'the first request waits for its answer');

    c.track('step');
    await c.setActive(false);
    expect(transport.bodies, hasLength(1), reason: 'one request at a time');

    transport.hold!.complete();
    await first;
    expect(transport.bodies, hasLength(2), reason: 'no tick by hand, the clock did not move');
    expect(names((transport.bodies.last['events'] as List).cast<Map<String, Object?>>()), ['step', 'heartbeat']);
  });

  /* Scenario A3: after quit no new request starts, session_end waits on disk for the next launch. */
  test('quit during a request lets it finish and starts no other', () async {
    final c = client()..start();
    transport.hold = Completer<void>();
    final first = c.tick();
    c.track('step');
    await c.setActive(false);
    c.quit();

    transport.hold!.complete();
    await first;
    await c.tick();
    expect(transport.bodies, hasLength(1), reason: 'only the request already on the wire');

    final stored = EventQueue('${c.directory}${Platform.pathSeparator}queue', clock, log, seeded())..seal();
    final lines = <String>[];
    for (var file = stored.oldest(); file != null; file = stored.oldest()) {
      lines.addAll(file.lines);
      stored.delete(file);
    }
    expect(names([for (final l in lines) jsonDecode(l) as Map<String, Object?>]), ['step', 'heartbeat', 'session_end']);
  });

  /* Scenario H2: analytics never breaks the app, even when nothing can be written. */
  test('an unwritable data folder never throws and says why', () async {
    final blocker = File('${temp.path}/not-a-folder')..writeAsStringSync('a file where the folder should be');
    final c = client(mode: HintDotMode.full, dataDirectory: blocker.path);
    c.start();
    c.setConsent(true);
    c.track('level_start');
    c.reportError('StateError', 'boom', '#0      main (package:app/main.dart:3:5)');
    clock.advance(const Duration(minutes: 1));
    c.flush();
    await c.tick();
    await c.setActive(false);
    c.quit();
    expect(log.warnings, isNotEmpty, reason: 'the developer sees why nothing is stored');
  });

  /* Scenario S7: the user moves the device clock back during a session. */
  test('the device clock going back neither ends the session nor counts negative time', () async {
    final c = client()..start();
    clock.advance(const Duration(seconds: 10));
    await c.tick();
    clock.advance(const Duration(hours: -1));
    await c.tick();
    c.track('after_the_jump');
    clock.advance(const Duration(seconds: 5));
    await c.tick();
    c.quit();
    final events = (await sent(client()..start())).where((e) => e['name'] != 'heartbeat').toList();
    expect(names(events), ['session_start', 'after_the_jump', 'session_end', 'session_start'],
        reason: 'one session: the jump is not a timeout');
    expect({for (final e in events.take(3)) e['session_id']}, hasLength(1));
    final end = props(events[2]);
    expect(end['engaged_ms'] as int, greaterThanOrEqualTo(0));
    expect(end['duration_ms'] as int, greaterThanOrEqualTo(0));
  });

  /* The server's answer to an accepted batch, naming the app's data epoch. */
  String epochAnswer(Object epoch) =>
      '{"success":true,"data":{"accepted":1,"rejected":0,"refused":[],"data_epoch":${jsonEncode(epoch)}}}';

  /* The server refuses the next batches as made for another data epoch than [epoch], until [accept]. */
  void refuseAsDeleted(int epoch) {
    transport
      ..status = 409
      ..answer = '{"success":false,"message":"The app\'s data was deleted.","code":"DATA_EPOCH_CHANGED",'
          '"args":{"dataEpoch":$epoch},"data":null}';
  }

  void accept(int epoch) {
    transport
      ..status = 202
      ..answer = epochAnswer(epoch);
  }

  /* The events sent from the [from]-th on, heartbeats and the test's own events left out. */
  List<Map<String, Object?>> sentFrom(int from) => [
        for (final e in transport.events.skip(from))
          if (e['name'] != 'heartbeat' && e['name'] != 'ping') e
      ];

  /* Scenario X1. */
  test('another data epoch starts the session and first_launch again', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.setConsent(true);
    transport.answer = epochAnswer(1765000000000);
    await sent(c);
    final before = transport.events.first;
    refuseAsDeleted(1766000000000);
    c.track('ping');
    await sent(c, rounds: 1);
    accept(1766000000000);
    final from = transport.events.length;
    final stored = jsonDecode(File('${c.directory}/state.json').readAsStringSync()) as Map;
    expect(stored.containsKey('session'), isFalse, reason: 'a kill now leaves no session to recover');
    expect(stored['data_epoch'], 1766000000000);

    c.flush();
    await c.tick();

    final after = sentFrom(from);
    expect(names(after), ['session_start', 'first_launch']);
    expect(after.map((e) => e['session_num']), everyElement(1));
    expect(after.map((e) => e['install_id']), everyElement(before['install_id']));
    expect(after.first['session_id'], isNot(before['session_id']));
    expect(names(transport.events), isNot(contains('session_end')), reason: 'the dropped session has no end');
  });

  /* Scenario X1: anonymous mode has no first_launch. */
  test('another data epoch in anonymous mode starts a session without first_launch', () async {
    final c = client()..start();
    transport.answer = epochAnswer(1765000000000);
    await sent(c);
    final before = transport.events.first['session_id'];
    refuseAsDeleted(1766000000000);
    c.track('ping');
    await sent(c, rounds: 1);
    accept(1766000000000);
    final from = transport.events.length;
    c.flush();
    await c.tick();

    final after = sentFrom(from);
    expect(names(after), ['session_start']);
    expect(after.first['session_id'], isNot(before));
  });

  /* Scenario X2. */
  test('another data epoch with no session open waits for the next', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.setConsent(true);
    transport.answer = epochAnswer(1765000000000);
    await sent(c);
    /* The heartbeat of the step away is answered with the new epoch: the app is in the background. */
    refuseAsDeleted(1766000000000);
    await c.setActive(false);
    accept(1766000000000);
    final from = transport.events.length;
    clock.advance(const Duration(minutes: 31));
    c.flush();
    await c.tick();
    expect(sentFrom(from), isEmpty, reason: 'nobody uses the app: no session, and none to end');

    await c.setActive(true);
    await sent(c);

    final after = sentFrom(from);
    expect(names(after), ['session_start', 'first_launch']);
    expect(after.map((e) => e['session_num']), everyElement(1));
  });

  /* Scenario X4. */
  test('every batch names the data epoch once known', () async {
    final c = client()..start();
    accept(1765000000000);
    await sent(c);
    c.track('menu_open');
    await sent(c);

    expect([for (final body in transport.bodies) body['data_epoch']], [null, 1765000000000]);
  });

  /* Scenario X1: what was queued for the deleted data is not sent, and another refusal stays a dropped batch. */
  test('a refusal for deleted data drops the queue without a warning', () async {
    final c = client()..start();
    accept(1765000000000);
    await sent(c);
    final gate = Completer<void>();
    transport.hold = gate;
    c
      ..track('menu_open')
      ..flush();
    final answered = c.tick();
    c.track('map_open');
    refuseAsDeleted(1766000000000);
    transport.hold = null;
    gate.complete();
    await answered;
    accept(1766000000000);
    await sent(c);

    expect(names(transport.events), isNot(contains('map_open')), reason: 'made for the deleted data');
    expect(log.warnings, isEmpty);

    transport
      ..status = 409
      ..answer = '{"success":false,"message":"Something else."}';
    c.track('shop_open');
    await sent(c, rounds: 1);
    expect(log.warnings, contains(contains('HTTP 409')));
  });

  /* Scenario X5: the messages outlive a refusal for deleted data, the one of the refused batch first. */
  test('a refusal for deleted data keeps the messages', () async {
    final c = client()..start();
    accept(1765000000000);
    await sent(c);
    final gate = Completer<void>();
    transport.hold = gate;
    c
      ..track('menu_open')
      ..sendFeedback('In the refused batch')
      ..flush();
    final answered = c.tick();
    c
      ..track('map_open')
      ..sendFeedback('Behind the batch on the wire');
    refuseAsDeleted(1766000000000);
    transport.hold = null;
    gate.complete();
    await answered;
    final events = transport.events.length;
    final bodies = transport.bodies.length;
    accept(1766000000000);
    await sent(c);

    final after = sentFrom(events);
    expect([for (final e in after) if (e['name'] == FeedbackRules.eventName) e['text']],
        ['In the refused batch', 'Behind the batch on the wire']);
    expect(names(after), isNot(contains('map_open')));
    expect(names(after), isNot(contains('menu_open')));
    expect({for (final body in transport.bodies.skip(bodies)) body['data_epoch']}, {1766000000000});
  });

  /* Scenario X1: an accepted answer with another epoch (the reset came while it was on its way) starts again too. */
  test('an accepted answer with another epoch starts the session again', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.setConsent(true);
    accept(1765000000000);
    await sent(c);
    final before = transport.events.first['session_id'];
    accept(1766000000000);
    c.track('ping');
    await sent(c);
    final from = transport.events.length;
    c.flush();
    await c.tick();

    final after = sentFrom(from);
    expect(names(after), ['session_start', 'first_launch']);
    expect(after.first['session_id'], isNot(before));
    expect(after.first['session_num'], 1);
  });

  /* Scenario X3. */
  test('the first data epoch keeps the session, an unreadable data epoch is ignored', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.setConsent(true);
    transport.answer = epochAnswer(1765000000000);
    await sent(c);
    for (final unreadable in <Object>['1766000000000', 1.5, {}]) {
      transport.answer = epochAnswer(unreadable);
      c.track('ping');
      await sent(c);
    }
    transport.answer = epochAnswer(1765000000000);
    final from = transport.events.length;
    c.track('map_open');
    await sent(c);

    expect([for (final e in sentFrom(from)) [e['name'], e['session_num']]], [
      ['map_open', 1]
    ]);
  });
}
