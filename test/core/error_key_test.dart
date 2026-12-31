import 'package:flutter_test/flutter_test.dart';
import 'package:hintdot_flutter/src/core/error_filter.dart';
import 'package:hintdot_flutter/src/core/error_key.dart';
import 'package:hintdot_flutter/src/core/stack_frame.dart';
import 'package:hintdot_flutter/src/core/stack_parser.dart';

/* A Dart VM trace as FlutterError and PlatformDispatcher hand it over. */
const _trace = '''
#0      List.first (dart:core-patch/growable_array.dart:343:5)
#1      _CartState.total.<anonymous closure> (package:my_app/cart/cart_page.dart:41:22)
#2      CartPage.build (package:my_app/cart/cart_page.dart:18:7)
<asynchronous suspension>
#3      StatelessElement.build (package:flutter/src/widgets/framework.dart:5799:49)
#4      main (file:///C:/Users/dev/my_app/lib/main.dart:9:3)
#5      _Timer._runTimers (dart:isolate-patch/timer_impl.dart:398)
''';

void main() {
  group('StackParser', () {
    test('a Dart trace becomes frames with Dart and Flutter not in-app', () {
      final frames = StackParser().parse(_trace);
      expect(frames.map((f) => (f.function, f.inApp)), [
        ('List.first', false),
        ('_CartState.total.<anonymous closure>', true),
        ('CartPage.build', true),
        ('StatelessElement.build', false),
        ('main', true),
        ('_Timer._runTimers', false),
      ]);
      expect(frames[1].module, 'package:my_app/cart/cart_page.dart');
      expect(frames[1].file, 'cart_page.dart');
      expect(frames[1].line, 41);
      expect(frames[1].column, 22);
      expect(frames[5].line, 398, reason: 'a frame with a line and no column');
      expect(frames[5].column, isNull);
      expect(ErrorKey.frame(frames), '_CartState.total.<anonymous closure>');
    });

    test('a file path is never sent, only its file name', () {
      final main = StackParser().parse(_trace)[4];
      expect(main.module, isNull);
      expect(main.file, 'main.dart');
      expect(main.toJson().toString(), isNot(contains('Users')));
    });

    test('the developer corrects what counts as the app', () {
      final parser = StackParser(inAppExcludes: {'my_app'}, inAppIncludes: {'flutter'});
      final frames = parser.parse(_trace);
      expect(frames[1].inApp, isFalse);
      expect(frames[3].inApp, isTrue);
      expect(StackParser().parse('#0      HintDot.track (package:hintdot_flutter/src/flutter/hintdot.dart:1:1)').single.inApp, isFalse,
          reason: "the SDK's own frames");
    });

    test('an obfuscated build has no frames to group by', () {
      const obfuscated = '''
*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***
pid: 19226, tid: 6103134208, name io.flutter.ui
build_id: 'bca64abfdfcc84d231bb8f1ccdbfbd8d'
    #00 abs 000000723d6346d7 _kDartIsolateSnapshotInstructions+0x1e26d7
    #01 abs 000000723d637527 _kDartIsolateSnapshotInstructions+0x1e5527
''';
      expect(StackParser().parse(obfuscated), isEmpty);
      expect(StackParser().parse(''), isEmpty);
    });

    test('a deep stack stops at the limit', () {
      final deep = List.generate(300, (i) => '#$i      Loop.step (package:my_app/loop.dart:1:1)').join('\n');
      expect(StackParser().parse(deep), hasLength(StackParser.maxFrames));
    });
  });

  group('ErrorKey', () {
    test('the message key masks quoted text, ids and numbers as the server does', () {
      expect(ErrorKey.message("The given key 'shop.bundle_offer' was not present"),
          "The given key '*' was not present");
      expect(ErrorKey.message('Request "load" failed after 45.5 s, id 0x1F'), "Request '*' failed after # s, id *");
      expect(ErrorKey.message('Session 0190a1b2-c3d4-7e5f-8a9b-0c1d2e3f4a5b ended, hash deadbeefdeadbeef01'),
          'Session * ended, hash *');
      expect(ErrorKey.message('Index 4 out of range 0..3'), 'Index # out of range #..#');
      expect(ErrorKey.message('x' * 250), hasLength(ErrorKey.maxMessage));
    });

    test('no in-app frame means no frame key', () {
      expect(ErrorKey.frame(const [StackFrame(function: 'List.first', inApp: false)]), isEmpty);
      expect(ErrorKey.frame(const [StackFrame(function: '  ', inApp: true)]), isEmpty);
    });
  });

  group('ErrorFilter', () {
    test('one error per frame per session, and the message decides without a frame', () {
      final now = DateTime.utc(2026);
      final filter = ErrorFilter();
      final frames = StackParser().parse(_trace);
      expect(filter.admit('StateError', 'No element 4', frames, now), isNotNull);
      expect(filter.admit('StateError', 'No element 5', frames, now), isNull, reason: 'the same frame');
      expect(filter.admit('RangeError', 'No element 4', frames, now), isNotNull, reason: 'another type');
      expect(filter.admit('Exception', 'slot 3 failed', const [], now), isNotNull);
      expect(filter.admit('Exception', 'slot 4 failed', const [], now), isNull, reason: 'the masked message');
      filter.reset();
      expect(filter.admit('StateError', 'No element 4', frames, now), isNotNull, reason: 'a new session');
    });
  });
}
