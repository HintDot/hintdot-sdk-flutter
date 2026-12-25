import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../core/feedback.dart';
import '../core/hintdot_client.dart';
import '../core/hintdot_config.dart';
import '../core/host.dart';
import '../core/state_store.dart';
import 'device_facts.dart';
import 'hintdot_navigator_observer.dart';
import 'http_transport.dart';
import 'native_hang_watch.dart';

/// The SDK's entry point.
///
/// Call [init] once, early in `main`. [track], [screen], [reportError], [setConsent], [sendFeedback],
/// [addLogLine] and [flush] never throw. Calls made before [init] completes are held in memory (at most
/// [maxPendingCalls]) and replayed when it does, timed at that moment.
abstract final class HintDot {
  /// The package version, sent as `flutter/<version>`. Matches `pubspec.yaml`.
  static const version = '0.1.0-rc.5';

  /// Calls held before [init] completes. Later ones are dropped with a warning.
  static const maxPendingCalls = 1000;

  static HintDotClient? _client;
  static bool _initStarted = false;
  static final List<void Function(HintDotClient)> _pending = [];
  static Timer? _timer;
  static _Lifecycle? _lifecycle;
  static NativeHangWatch? _hangs;
  static HintDotLog _log = const _DebugLog();

  /// True once [init] has started the SDK.
  static bool get isInitialized => _client != null;

  /// The user's stored consent answer. [HintDotConsent.unknown] before [init] completes.
  static HintDotConsent get consent => _client?.consent ?? HintDotConsent.unknown;

  /// True while the user has opted out of all collection. `false` before [init] completes.
  static bool get optedOut => _client?.optedOut ?? false;

  /// Starts the SDK: reads the device and the app's version and build from the plugin's native
  /// part, loads the stored state, recovers a session the last run left open, starts a new one,
  /// hooks uncaught errors ([FlutterError.onError], [PlatformDispatcher.onError], chained to the
  /// handlers already set) and the app's lifecycle, then replays the calls made before.
  ///
  /// An app launched in the background (a silent push, a background fetch) starts no session: the
  /// recovery, the session and `first_launch` wait until it is first resumed, and events tracked
  /// before are held in memory until then.
  ///
  /// A debug or profile build, or one running on an emulator, sends its events every 2 seconds.
  /// [appVersion] and [appBuild] override what the native part reports. A second
  /// call is ignored with a warning. Throws [ArgumentError] when [apiKey] or [endpoint] is empty.
  static Future<void> init({
    required String apiKey,
    required String endpoint,
    HintDotMode mode = HintDotMode.full,
    bool reportErrors = true,
    String? appVersion,
    String? appBuild,
    Set<String> inAppIncludes = const {},
    Set<String> inAppExcludes = const {},
    HintDotLog? log,
    @visibleForTesting HintDotTransport? transport,
  }) async {
    if (apiKey.isEmpty || endpoint.isEmpty) {
      throw ArgumentError('An API key and an endpoint are required.');
    }
    if (_initStarted) {
      _log.warn('HintDot.init was called again; the second call is ignored.');
      return;
    }
    _initStarted = true;
    _log = log ?? const _DebugLog();
    WidgetsFlutterBinding.ensureInitialized();
    DeviceFacts facts;
    try {
      facts = await DeviceFacts.read();
    } on Object catch (e) {
      _log.warn('The SDK could not read the device ($e); analytics stays off for this run.');
      _pending.clear();
      return;
    }
    if (facts.dataDirectory.isEmpty) {
      _log.warn('The device gave no data folder; analytics stays off for this run.');
      _pending.clear();
      return;
    }
    final config = HintDotConfig(
      apiKey: apiKey,
      endpoint: endpoint,
      mode: mode,
      appVersion: appVersion ?? facts.appVersion,
      appBuild: appBuild ?? facts.appBuild,
      platform: DeviceFacts.platform,
      sdk: 'flutter/$version',
      engine: 'flutter',
      engineVersion: FlutterVersion.version ?? '',
      debug: !kReleaseMode || facts.emulator,
      reportErrors: reportErrors,
      inAppIncludes: inAppIncludes,
      inAppExcludes: inAppExcludes,
    );
    /* A breakpoint stops a debug build on purpose. */
    final hangs = kDebugMode ? null : NativeHangWatch(DeviceFacts.channel, _log);
    final client = HintDotClient(
      config,
      HintDotHost(
        transport: transport ?? HttpTransport(),
        dataDirectory: facts.dataDirectory,
        log: _log,
        deviceProps: facts.sessionProps,
        processId: facts.processId,
        recentExits: facts.recentExits,
        watchHangs: hangs?.run,
      ),
    );
    /* Read and observed in one synchronous step, so no lifecycle change falls between the two. */
    client.start(active: WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed);
    _client = client;
    hangs?.listen(client);
    _hangs = hangs;
    _hookErrors(client);
    _hookDebugPrint(client);
    _lifecycle = _Lifecycle(client);
    WidgetsBinding.instance.addObserver(_lifecycle!);
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => unawaited(client.tick()));
    for (final call in _pending) {
      call(client);
    }
    _pending.clear();
  }

  /// Queues a custom event. A name or property that breaks the server's rules is dropped with a
  /// warning in the console.
  static void track(String name, [Map<String, Object?>? props]) => _call((c) => c.track(name, props));

  /// The user opened the screen [name]. [navigatorObserver] calls it for named routes. A
  /// `screen_view` is sent only when the name differs from the current screen.
  static void screen(String name) => _call((c) => c.screenView(name));

  /// Reports a caught error the app wants to see on the Errors screen.
  static void reportError(Object error, [StackTrace? stack]) =>
      _call((c) => c.reportError(error.runtimeType.toString(), error.toString(), (stack ?? StackTrace.current).toString()));

  /// Records the user's consent answer (see [HintDotClient.setConsent]).
  static void setConsent(bool granted) => _call((c) => c.setConsent(granted));

  /// The user's "do not count me" for the app's settings or privacy screen (see
  /// [HintDotClient.setOptOut]): `true` deletes what is queued and sends nothing, also on later
  /// launches. `false` starts again as on a first launch, with no consent answer.
  static void setOptOut(bool optedOut) => _call((c) => c.setOptOut(optedOut));

  /// Sends a message the user wrote in the app's own feedback form, without waiting for the send interval. The SDK
  /// draws no form: the app shows its own, with an "Attach technical details" check that is off until the user ticks
  /// it, and the list of what it attaches under it: app version, platform and the last lines of the app's log.
  ///
  /// With consent, or in anonymous mode, the message belongs to the user's session like any event, so the Feedback
  /// screen shows what the user did before it. Without consent it is still sent, as the message alone: no install
  /// id, session or device, and the version and platform only when the user attached the details. An empty text is
  /// not sent, one over 4,096 characters is cut, and more than 5 messages a minute are dropped, each with a console
  /// warning.
  ///
  /// [attachDetails]: the last 4,096 characters of the log go with the message, every absolute path cut to its file
  /// name. The log is what `debugPrint` printed and the errors the SDK saw, and any line handed to [addLogLine].
  static void sendFeedback(String text,
          {HintDotFeedbackCategory? category, Map<String, Object?>? props, bool attachDetails = false}) =>
      _call((c) {
        c.sendFeedback(text, category: category, props: props, attachDetails: attachDetails);
        /* Now, not at the next tick: a user often leaves the app right after writing. */
        unawaited(c.tick());
      });

  /// Keeps one line of the app's log for a message that attaches it ([sendFeedback]), for an app with its own
  /// logger (`Logger.root.onRecord.listen((r) => HintDot.addLogLine(r.message))`). Kept in memory only, never sent
  /// otherwise. `debugPrint` lines are kept without it.
  static void addLogLine(String line) => _call((c) => c.addLogLine(line));

  /// Sends the queued events at the next tick, without waiting for the interval.
  static void flush() => _call((c) => c.flush());

  /// An observer for `MaterialApp.navigatorObservers` that reports named page routes as screens.
  /// [nameExtractor] names a route the app's router does not name in `settings.name`.
  static HintDotNavigatorObserver navigatorObserver({String? Function(Route<dynamic> route)? nameExtractor}) =>
      HintDotNavigatorObserver(screen, nameExtractor: nameExtractor);

  static void _call(void Function(HintDotClient client) call) {
    try {
      final client = _client;
      if (client != null) {
        call(client);
      } else if (_pending.length < maxPendingCalls) {
        _pending.add(call);
      } else {
        _log.warn('More than $maxPendingCalls calls before HintDot.init; this one was dropped.');
      }
    } on Object catch (e) {
      _log.warn('The SDK failed: $e');
    }
  }

  static void _hookErrors(HintDotClient client) {
    final flutterPrevious = FlutterError.onError;
    FlutterError.onError = (details) {
      _report(client, details.exception, details.stack);
      if (flutterPrevious != null) {
        flutterPrevious(details);
      } else {
        FlutterError.presentError(details);
      }
    };
    final platformPrevious = PlatformDispatcher.instance.onError;
    PlatformDispatcher.instance.onError = (error, stack) {
      _report(client, error, stack);
      return platformPrevious?.call(error, stack) ?? false;
    };
  }

  /* Every debugPrint line, chained to the function already set, is kept for a message's attached log. The SDK's own are not. */
  static void _hookDebugPrint(HintDotClient client) {
    final previous = debugPrint;
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null && !message.startsWith(_DebugLog.prefix)) {
        try {
          client.addLogLine(message);
        } on Object catch (e) {
          _log.warn('The SDK failed to keep a log line: $e');
        }
      }
      previous(message, wrapWidth: wrapWidth);
    };
  }

  static void _report(HintDotClient client, Object error, StackTrace? stack) {
    try {
      client.addLogLine('${error.runtimeType}: $error');
      client.reportError(error.runtimeType.toString(), error.toString(), stack?.toString() ?? '');
    } on Object catch (e) {
      _log.warn('The SDK failed to report an error: $e');
    }
  }

  /// The running client, for tests. Null before [init] completes.
  @visibleForTesting
  static HintDotClient? get debugClient => _client;

  /// Stops the SDK and forgets it, for tests of an app. The next [init] starts afresh. The error
  /// handlers [init] installed stay in place.
  @visibleForTesting
  static void reset() {
    _timer?.cancel();
    _timer = null;
    final lifecycle = _lifecycle;
    if (lifecycle != null) {
      WidgetsBinding.instance.removeObserver(lifecycle);
    }
    _lifecycle = null;
    _client?.quit();
    _client = null;
    _hangs?.close();
    _hangs = null;
    _initStarted = false;
    _pending.clear();
  }
}

/* The app's lifecycle as the client's foreground state: inactive is a passing state (a call overlay, the switcher). */
final class _Lifecycle with WidgetsBindingObserver {
  _Lifecycle(this._client);

  final HintDotClient _client;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.resumed:
        unawaited(_client.setActive(true));
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        unawaited(_client.setActive(false));
      case AppLifecycleState.detached:
        _client.quit();
      case AppLifecycleState.inactive:
        break;
    }
  }
}

/* Warnings to the console in debug builds only: a release build stays quiet. */
final class _DebugLog implements HintDotLog {
  const _DebugLog();

  /* What starts every line the SDK prints, so its own lines are never kept for a message. */
  static const prefix = '[hintdot_flutter] ';

  @override
  void warn(String message) {
    if (kDebugMode) {
      debugPrint('$prefix$message');
    }
  }
}
