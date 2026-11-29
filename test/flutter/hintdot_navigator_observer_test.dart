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

  /* Scenario V2: a change under the top screen is not a view. */
  testWidgets('removing or replacing a route under the top one reports nothing', (tester) async {
    final screens = <String>[];
    final navigator = GlobalKey<NavigatorState>();
    Route<void> page(String name) =>
        MaterialPageRoute<void>(settings: RouteSettings(name: name), builder: (_) => Text(name));
    await tester.pumpWidget(MaterialApp(
      navigatorKey: navigator,
      navigatorObservers: [HintDotNavigatorObserver(screens.add)],
      onGenerateRoute: (settings) => page(settings.name!),
      initialRoute: 'old',
    ));
    final middle = page('middle');
    navigator.currentState!.push(middle);
    await tester.pumpAndSettle();
    navigator.currentState!.push(page('current'));
    await tester.pumpAndSettle();
    navigator.currentState!.removeRoute(middle);
    await tester.pumpAndSettle();
    final current = ModalRoute.of(tester.element(find.text('current')))!;
    navigator.currentState!.replaceRouteBelow(anchorRoute: current, newRoute: page('below'));
    await tester.pumpAndSettle();
    expect(screens, ['old', 'middle', 'current']);

    navigator.currentState!.pushAndRemoveUntil(page('fresh'), (_) => false);
    await tester.pumpAndSettle();
    expect(screens, ['old', 'middle', 'current', 'fresh'], reason: 'the routes removed under it are not views');

    navigator.currentState!.removeRoute(ModalRoute.of(tester.element(find.text('fresh')))!);
    navigator.currentState!.push(page('next'));
    await tester.pumpAndSettle();
    expect(screens.last, 'next');
  });

  /* Scenario V2: an app that makes a new observer on each build. */
  testWidgets('an observer made again on a rebuild still reports the pop', (tester) async {
    final screens = <String>[];
    final navigator = GlobalKey<NavigatorState>();
    late StateSetter rebuild;
    await tester.pumpWidget(StatefulBuilder(builder: (context, setState) {
      rebuild = setState;
      return MaterialApp(
        navigatorKey: navigator,
        navigatorObservers: [HintDotNavigatorObserver(screens.add)],
        initialRoute: 'old',
        routes: {'old': (_) => const Text('old'), 'current': (_) => const Text('current')},
      );
    }));
    navigator.currentState!.pushNamed('current');
    await tester.pumpAndSettle();
    rebuild(() {});
    await tester.pumpAndSettle();
    navigator.currentState!.pop();
    await tester.pumpAndSettle();
    expect(screens, ['old', 'current', 'old']);
  });

  /* Scenario V2: the pages API. */
  testWidgets('a page put under the top one is not a view, a page moved to the top is', (tester) async {
    final screens = <String>[];
    Page<void> page(String name) => MaterialPage<void>(key: ValueKey(name), name: name, child: Text(name));
    Future<void> show(List<String> names) async {
      await tester.pumpWidget(MaterialApp(
        home: Navigator(
          observers: [HintDotNavigatorObserver(screens.add)],
          pages: [for (final n in names) page(n)],
          onDidRemovePage: (_) {},
        ),
      ));
      await tester.pumpAndSettle();
    }

    await show(['old', 'current']);
    expect(screens, ['current'], reason: 'the page under the top one was never on display');
    await show(['old', 'inserted', 'current']);
    expect(screens, ['current']);
    await show(['old', 'current', 'inserted']);
    expect(screens, ['current', 'inserted'], reason: 'a page moved to the top by its key, with no push');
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
