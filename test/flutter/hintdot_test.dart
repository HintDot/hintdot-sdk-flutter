import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hintdot_flutter/hintdot_flutter.dart';
import 'package:hintdot_flutter/src/flutter/device_facts.dart';

import '../core/fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late TempDir temp;
  late FakeTransport transport;
  late MemoryLog log;
  late FlutterExceptionHandler? flutterBefore;
  late ErrorCallback? platformBefore;

  setUp(() {
    temp = TempDir();
    transport = FakeTransport();
    log = MemoryLog();
    /* An ordinary launch: the app is in the front when init runs. */
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    flutterBefore = FlutterError.onError;
    platformBefore = PlatformDispatcher.instance.onError;
    messenger.setMockMethodCallHandler(DeviceFacts.channel, (call) async {
      expect(call.method, 'info');
      return {
        'data_dir': temp.path,
        'model': 'Pixel 9',
        'manufacturer': 'Google',
        'os_version': 'Android 15 (API 35)',
        'version': '2.4.0',
        'build': '412',
        'emulator': false,
        'tablet': false,
      };
    });
  });

  tearDown(() {
    HintDot.reset();
    FlutterError.onError = flutterBefore;
    PlatformDispatcher.instance.onError = platformBefore;
    messenger.setMockMethodCallHandler(DeviceFacts.channel, null);
    temp.dispose();
  });

  Future<void> init() => HintDot.init(apiKey: 'key', endpoint: 'http://localhost', mode: HintDotMode.anonymous, log: log,
      transport: transport);

  List<String> queuedNames() {
    final client = HintDot.debugClient!;
    client.queue.seal();
    final names = <String>[];
    for (var file = client.queue.oldest(); file != null; file = client.queue.oldest()) {
      names.addAll(file.lines.map((line) => RegExp('"name":"([^"]+)"').firstMatch(line)!.group(1)!));
      client.queue.delete(file);
    }
    return names;
  }

  test('calls before init are held and replayed, with the device and the app from the native part', () async {
    HintDot.track('early');
    HintDot.screen('home');
    expect(HintDot.isInitialized, isFalse);
    await init();
    expect(HintDot.isInitialized, isTrue);
    expect(queuedNames(), ['session_start', 'early', 'screen_view']);

    HintDot.debugClient!.flush();
    HintDot.track('later');
    await HintDot.debugClient!.tick();
    final sent = transport.events.last;
    expect(sent['app_version'], '2.4.0');
    expect(sent['app_build'], '412');
    expect(sent['platform'], isNotEmpty);
    expect(sent['engine'], 'flutter');
    expect(sent['screen_name'], 'home');
    expect(transport.bodies.last.containsKey('debug'), isFalse, reason: 'builds are kept apart by key, not by a flag');
  });

  /* Scenario P5: debugPrint lines, the errors the SDK sees and lines handed to addLogLine are kept, the SDK's own are not. */
  test("debugPrint lines, errors and addLogLine are kept for a message's attached log", () async {
    await init();
    debugPrint('Loaded level 3');
    debugPrint('[hintdot_flutter] the SDK\'s own line');
    HintDot.addLogLine('from the app logger');
    PlatformDispatcher.instance.onError!(StateError('boom'), StackTrace.current);
    HintDot.sendFeedback('It broke', category: HintDotFeedbackCategory.bug, attachDetails: true);
    for (var i = 0; i < 10; i++) {
      await Future<void>.delayed(Duration.zero);
    }

    final message = transport.events.firstWhere((e) => e['name'] == 'feedback');
    expect(message['text'], 'It broke');
    expect(message['log'], 'Loaded level 3\nfrom the app logger\nStateError: Bad state: boom');
  });

  test('a second init is ignored with a warning', () async {
    await init();
    await init();
    expect(log.warnings, contains(contains('called again')));
  });

  test('a device that does not answer leaves the SDK off without throwing', () async {
    messenger.setMockMethodCallHandler(DeviceFacts.channel, (call) async => throw PlatformException(code: 'x'));
    HintDot.track('dropped');
    await init();
    expect(HintDot.isInitialized, isFalse);
    expect(log.warnings.single, contains('stays off'));
    HintDot.track('also dropped');
    expect(HintDot.consent, HintDotConsent.unknown);
  });

  test('uncaught errors are reported and passed on to the handlers set before', () async {
    final flutterSeen = <Object>[];
    FlutterError.onError = (details) => flutterSeen.add(details.exception);
    PlatformDispatcher.instance.onError = (error, stack) => true;
    await init();

    final stack = StackTrace.fromString('#0      CartPage.build (package:my_app/cart_page.dart:18:7)');
    FlutterError.onError!(FlutterErrorDetails(exception: StateError('Bad state: No element'), stack: stack));
    final handled = PlatformDispatcher.instance.onError!(const FormatException('bad json'), stack);

    expect(flutterSeen, [isA<StateError>()], reason: 'the app keeps its own handler');
    expect(handled, isTrue, reason: "the earlier handler's answer stands");
    final names = queuedNames();
    expect(names.where((n) => n == 'error'), hasLength(2));
  });

  test('a caught error is reported with its own stack', () async {
    await init();
    HintDot.reportError(ArgumentError('no coupon'), StackTrace.fromString('#0      Shop.apply (package:my_app/shop.dart:3:1)'));
    expect(queuedNames(), contains('error'));
  });

  /* Scenario A5. */
  test('a launch in the background opens the session only when the app is resumed', () async {
    /* A silent push on iOS: main() runs with the app inactive and in the background. */
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await init();
    HintDot.track('synced');
    expect(queuedNames(), isEmpty);

    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await pumpEventQueue();
    expect(queuedNames(), ['session_start', 'synced']);
  });

  test('the background sends at once; coming back says so', () async {
    await init();
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(transport.bodies, isEmpty, reason: 'inactive is a passing state');
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await pumpEventQueue();
    final heartbeats = transport.events.where((e) => e['name'] == 'heartbeat').toList();
    expect((heartbeats.single['props'] as Map)['focused'], false, reason: 'one absence, however many states it passes');

    TestWidgetsFlutterBinding.instance.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await pumpEventQueue();
    HintDot.debugClient!.flush();
    await HintDot.debugClient!.tick();
    expect(transport.events.last['name'], 'heartbeat');
    expect((transport.events.last['props'] as Map)['focused'], true);
  });
}
