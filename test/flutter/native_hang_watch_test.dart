import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hintdot_flutter/src/flutter/device_facts.dart';
import 'package:hintdot_flutter/src/flutter/native_hang_watch.dart';

import '../core/fakes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late TempDir temp;
  setUp(() => temp = TempDir());
  tearDown(() {
    messenger.setMockMethodCallHandler(DeviceFacts.channel, null);
    temp.dispose();
  });

  test('a silence the native watch reports becomes a freeze of the session', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(DeviceFacts.channel, (call) async {
      calls.add(call);
      return null;
    });
    final clock = FakeClock();
    final log = MemoryLog();
    final transport = FakeTransport();
    final hangs = NativeHangWatch(DeviceFacts.channel, log);
    final client = testClient(temp, clock, transport, log, watchHangs: hangs.run)..start();
    hangs.listen(client);
    await Future<void>.delayed(Duration.zero);
    expect(calls.single.method, 'watch');
    expect(calls.single.arguments, {'mark': endsWith('hang'), 'report_from': 2000, 'mark_from': 5000});

    final since = clock.utcNow.millisecondsSinceEpoch;
    clock.advance(const Duration(seconds: 3));
    await messenger.handlePlatformMessage(
        DeviceFacts.channel.name,
        DeviceFacts.channel.codec
            .encodeMethodCall(MethodCall('freeze', {'since': since, 'duration': 3000, 'gap': 510})),
        (_) {});
    client.flush();
    await client.tick();
    expect([for (final e in transport.events) e['name']], ['session_start', 'freeze']);
    hangs.close();
  });

  test('a platform without the watch only warns', () async {
    final log = MemoryLog();
    NativeHangWatch(DeviceFacts.channel, log).run(true, 'hang');
    await pumpEventQueue();
    expect(log.warnings.single, contains('did not start'));
  });

  test("Android's records come with the device's facts, a broken one left out", () async {
    messenger.setMockMethodCallHandler(
        DeviceFacts.channel,
        (_) async => {
              'data_dir': '/data',
              'pid': 12,
              'exits': [
                {'pid': 11, 'at': 1000, 'reason': 6, 'importance': 100},
                {'pid': 10},
              ],
            });
    final facts = await DeviceFacts.read();
    expect(facts.processId, 12);
    expect(facts.recentExits.single.reason, 6);
    expect(facts.recentExits.single.at, DateTime.utc(1970, 1, 1, 0, 0, 1));
  });
}
