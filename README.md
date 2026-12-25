# hintdot_flutter

[HintDot](https://hintdot.com) analytics for Flutter apps on Android and iOS: sessions, screens, custom
events and Dart errors, queued on the device and sent in batches. Flutter 3.27 or later.

## Install

The package is not on pub.dev yet. Add it from git, pinned to a release tag:

```yaml
dependencies:
  hintdot_flutter:
    git:
      url: https://github.com/HintDot/hintdot-sdk-flutter.git
      ref: <version>
```

Replace `<version>` with a tag from [Releases](https://github.com/HintDot/hintdot-sdk-flutter/releases),
such as `v0.1.0`: the newest one marked Latest, or a pre-release to try what comes next. A tag keeps
the version fixed until you change it.

## Use

```dart
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await HintDot.init(apiKey: 'your-key', endpoint: 'https://api.hintdot.com');
  runApp(MaterialApp(navigatorObservers: [HintDot.navigatorObserver()], home: const HomePage()));
}

HintDot.track('item_bought', {'item': 'sword', 'price': 120});
HintDot.screen('checkout');            // for a screen that is not a named route
HintDot.reportError(error, stack);     // a caught error the Errors screen should show
HintDot.setConsent(true);              // full mode: nothing sent before this, an install id after
HintDot.setOptOut(true);               // "do not count me" in settings: nothing is sent at all
HintDot.sendFeedback(text, category: HintDotFeedbackCategory.bug, attachDetails: details); // the app's own form
```

`sendFeedback` takes what the user wrote and whether the user ticked "Attach technical details" in the app's form
(off until ticked): then the app's last log lines go with the message, what `debugPrint` printed and lines handed to
`HintDot.addLogLine`. Without consent the message is still sent, alone, with no id or session.

On iOS the plugin carries Apple's privacy manifest (`PrivacyInfo.xcprivacy`): an install id, product interaction, crash
and other diagnostic data, for analytics, linked to the user, not used for tracking. An app that calls `sendFeedback`
declares the user's text in its own manifest.

## What it sends

- `session_start` / `session_end` from the app lifecycle: 30 minutes in the background end a
  session. A session the OS killed ends on the next launch (`reason: recovered`).
- `heartbeat` while the app is in front and quiet, and on going to the background.
- `screen_view` when the top named page route changes, with `previous_screen` and
  `previous_engaged_ms`. Every event carries `screen_name`.
- `first_launch` (full mode, at consent), `app_update` with `previous_version` and `previous_build`.
- `error` for `FlutterError.onError` and `PlatformDispatcher.onError`, with the stack and its
  parsed `frames`. Once per type and first in-app frame per session.
- Device: `device_model`, `device_manufacturer`, `device_type`, `os_version`, `screen`, `language`
  on `session_start`. Version and build from the app's own manifest. Debug and profile builds and
  emulators are sent as `debug`.

No third-party package: the device facts come from this plugin's own Kotlin and Swift code.

## Layout

- `lib/src/core/`: the engine-free SDK (queue, sending, sessions, consent, stack parsing), tested
  with fakes for the clock, the transport and the log.
- `lib/src/flutter/`: the Flutter layer (`HintDot`, lifecycle, error hooks, `HintDotNavigatorObserver`,
  `HttpTransport`, `DeviceFacts`).
- `android/`, `ios/`: the native part, the `info` call on the `hintdot_flutter` channel.
- `example/`: a two-screen app. Run it with
  `flutter run --dart-define=HINTDOT_API_KEY=<key> --dart-define=HINTDOT_ENDPOINT=<url>`.

## Verify

```
flutter test
flutter analyze
```

The Android part compiles with `flutter build apk --debug` in `example/`. The iOS part needs a Mac
(`flutter build ios --debug --no-codesign`). CI builds both.
The example builds for iOS with Swift Package Manager, Flutter's default, not with CocoaPods. The plugin itself supports both.

## Contributing and security

Issues are welcome. For pull requests see [CONTRIBUTING.md](CONTRIBUTING.md). Report a
vulnerability privately as described in [SECURITY.md](SECURITY.md).

## License

[MIT](LICENSE)
