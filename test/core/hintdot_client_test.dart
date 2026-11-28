import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:hintdot_flutter/src/core/hintdot_client.dart';
import 'package:hintdot_flutter/src/core/hintdot_config.dart';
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
        ),
      );

  /* Sends everything queued and returns every event the server got, in order. */
  Future<List<Map<String, Object?>>> sent(HintDotClient c) async {
    for (var i = 0; i < 10 && c.queue.count() > 0; i++) {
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
  test('full mode is anonymous until consent, then the same session goes on with an install id', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.track('before');
    c.setConsent(true);
    c.track('after');
    final events = await sent(c);
    expect(names(events), ['session_start', 'before', 'first_launch', 'after']);
    expect(events.take(2).any((e) => e.containsKey('install_id') || e.containsKey('session_num')), isFalse);
    expect(events.last['install_id'], isA<String>());
    expect(events[2]['install_id'], events.last['install_id']);
    expect(events.last['session_num'], 1);
    expect(events.map((e) => e['session_id']).toSet(), hasLength(1), reason: 'one session');
    expect(events.map((e) => e['seq']), [0, 1, 2, 3]);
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
  test('a yes, a withdrawal and an opt-out delete the anonymous id', () async {
    final c = client(mode: HintDotMode.full)..start();
    final before = (await sent(c)).last['anon_id'] as String?;
    expect(before, isNotNull, reason: 'full mode before the answer is anonymous');

    c.setConsent(true);
    c.track('a');
    final identified = (await sent(c)).last;
    expect(identified, isNot(contains('anon_id')), reason: 'the install id replaces it');
    expect(File('${c.directory}/state.json').readAsStringSync(), isNot(contains(before)));

    c.setConsent(false);
    c.track('b');
    final withdrawn = (await sent(c)).last['anon_id'] as String?;
    expect(withdrawn, allOf(isNotNull, isNot(before)), reason: 'a new one, never the old one back');

    c.setOptOut(true);
    expect(File('${c.directory}/state.json').readAsStringSync(), isNot(contains(withdrawn)));
    c.setOptOut(false);
    c.track('c');
    expect((await sent(c)).last['anon_id'], isNot(withdrawn));
  });

  /* Scenario C3. */
  test('a withdrawal deletes the id and its events, and collecting goes on anonymously', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.setConsent(true);
    c.track('a');
    final identified = c.queue.count();
    expect(identified, greaterThan(0));
    c.setConsent(false);
    c.track('b');
    final events = await sent(c);
    expect(names(events), ['session_start', 'b'], reason: 'the queue went with the id, a new session began');
    expect(events.any((e) => e.containsKey('install_id') || e.containsKey('session_num')), isFalse);
    c.quit();
    final next = client(mode: HintDotMode.full)..start();
    next.track('c');
    expect(next.consent, HintDotConsent.denied);
    final later = await sent(next);
    expect(names(later), contains('c'));
    expect(later.any((e) => e.containsKey('install_id')), isFalse, reason: 'the next launch stays anonymous');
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
  test('opting back in starts anonymously with a new session', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.setConsent(true);
    c.setOptOut(true);
    c.setOptOut(false);
    c.track('a');
    final events = await sent(c);
    expect(names(events), ['session_start', 'a']);
    expect(events.any((e) => e.containsKey('install_id')), isFalse);
    expect(c.consent, HintDotConsent.unknown);
  });

  /* Scenario C3: a "no" before any "yes" has nothing to delete. */
  test('a no before any yes keeps the session', () async {
    final c = client(mode: HintDotMode.full)..start();
    c.track('a');
    c.setConsent(false);
    c.track('b');
    final events = await sent(c);
    expect(names(events), ['session_start', 'a', 'b']);
    expect(events.map((e) => e['session_id']).toSet(), hasLength(1));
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
    expect(props(transport.events.last), {'focused': false});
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

  test('a new version or build is an app_update with the previous ones', () async {
    client().start();
    final next = client(version: '1.0.0', build: '11')..start();
    final update = (await sent(next)).firstWhere((e) => e['name'] == 'app_update');
    expect(props(update), {'previous_version': '1.0.0', 'previous_build': '10'});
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
    expect(props(transport.events.last), {'focused': true});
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
  test('full mode sends heartbeats before the player answers, without an install id', () async {
    final c = client(mode: HintDotMode.full)..start();
    await sent(c);
    clock.advance(HintDotClient.heartbeatInterval);
    await c.tick();
    expect(transport.events.last['name'], 'heartbeat');
    expect(transport.events.last, isNot(contains('install_id')));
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
}
