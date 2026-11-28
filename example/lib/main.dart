import 'package:flutter/material.dart';
import 'package:hintdot_flutter/hintdot_flutter.dart';

/* The key and endpoint come from --dart-define, so no key is written into the example. */
const _apiKey = String.fromEnvironment('HINTDOT_API_KEY');
const _endpoint = String.fromEnvironment('HINTDOT_ENDPOINT', defaultValue: 'http://10.0.2.2:8080');

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (_apiKey.isNotEmpty) {
    await HintDot.init(apiKey: _apiKey, endpoint: _endpoint, mode: HintDotMode.anonymous);
  }
  runApp(const ExampleApp());
}

/// Two named screens: opening and leaving the second one sends `screen_view`s.
class ExampleApp extends StatelessWidget {
  /// The app.
  const ExampleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorObservers: [HintDot.navigatorObserver()],
      initialRoute: 'home',
      routes: {
        'home': (_) => const HomePage(),
        'settings': (_) => const SettingsPage(),
      },
    );
  }
}

/// The first screen.
class HomePage extends StatelessWidget {
  /// The first screen.
  const HomePage({super.key});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Home')),
      body: Column(
        children: [
          ElevatedButton(
            onPressed: () => HintDot.track('item_bought', {'item': 'sword', 'price': 120}),
            child: const Text('Track an event'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.of(context).pushNamed('settings'),
            child: const Text('Open settings'),
          ),
          ElevatedButton(
            onPressed: () => throw StateError('A test error from the example'),
            child: const Text('Throw an error'),
          ),
        ],
      ),
    );
  }
}

/// The second screen.
class SettingsPage extends StatelessWidget {
  /// The second screen.
  const SettingsPage({super.key});

  @override
  Widget build(BuildContext context) => Scaffold(appBar: AppBar(title: const Text('Settings')));
}
