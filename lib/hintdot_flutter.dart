/// HintDot for Flutter apps on Android and iOS: sessions, screens, custom events and Dart
/// errors, queued on the device and sent in batches.
///
/// ```dart
/// Future<void> main() async {
///   await HintDot.init(apiKey: 'your-key', endpoint: 'https://api.hintdot.com');
///   runApp(MaterialApp(navigatorObservers: [HintDot.navigatorObserver()], home: const HomePage()));
/// }
/// ```
library;

export 'src/core/feedback.dart' show HintDotFeedbackCategory;
export 'src/core/hintdot_config.dart' show HintDotMode;
export 'src/core/host.dart' show HintDotLog;
export 'src/core/state_store.dart' show HintDotConsent;
export 'src/flutter/hintdot.dart' show HintDot;
export 'src/flutter/hintdot_navigator_observer.dart' show HintDotNavigatorObserver;
