import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hintdot_flutter/hintdot_flutter.dart';

void main() {
  testWidgets('named page routes are screens, dialogs and unnamed routes are not', (tester) async {
    final screens = <String>[];
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigator,
      navigatorObservers: [HintDotNavigatorObserver(screens.add)],
      initialRoute: 'home',
      routes: {
        'home': (_) => const Text('home'),
        'settings': (_) => const Text('settings'),
      },
    ));
    navigator.currentState!.pushNamed('settings');
    await tester.pumpAndSettle();
    showDialog<void>(context: navigator.currentContext!, builder: (_) => const Text('dialog'));
    await tester.pumpAndSettle();
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    navigator.currentState!.push(MaterialPageRoute<void>(builder: (_) => const Text('unnamed')));
    await tester.pumpAndSettle();
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    navigator.currentState!.pop();
    await tester.pumpAndSettle();

    /* The observer reports the top screen. The SDK drops a repeat of the current one. */
    expect(screens, ['home', 'settings', 'settings', 'settings', 'home']);
  });

  testWidgets('a router without route names is named by the extractor', (tester) async {
    final screens = <String>[];
    await tester.pumpWidget(MaterialApp(
      navigatorObservers: [
        HintDotNavigatorObserver(screens.add, nameExtractor: (route) => route is MaterialPageRoute ? 'page' : null),
      ],
      home: const Text('home'),
    ));
    expect(screens, ['page']);
  });
}
