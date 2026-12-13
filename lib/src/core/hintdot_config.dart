/// How the SDK identifies the user.
enum HintDotMode {
  /// Waits for the user's answer: nothing is stored or sent before it. An install id once the user
  /// agrees (retention and returning users). Nothing at all after a refusal or a withdrawal.
  full,

  /// Never an identifier on the device, whatever the user answers: the server counts users by a
  /// salted hash. No retention. Every user from the start: the developer's choice for the whole app,
  /// which needs a consent-free legal basis, never a fallback after a user's refusal.
  anonymous,
}

/// What the developer configures and what the app reports about itself.
final class HintDotConfig {
  /// A configuration. [apiKey] and [endpoint] are required and must not be empty.
  const HintDotConfig({
    required this.apiKey,
    required this.endpoint,
    this.mode = HintDotMode.full,
    this.appVersion = '',
    this.appBuild = '',
    this.platform = '',
    this.sdk = '',
    this.engine = '',
    this.engineVersion = '',
    this.debug = false,
    this.reportErrors = true,
    this.inAppIncludes = const {},
    this.inAppExcludes = const {},
  });

  /// The app's ingestion key from the dashboard.
  final String apiKey;

  /// The service's base URL, `https://api.hintdot.com`.
  final String endpoint;

  /// The identification mode.
  final HintDotMode mode;

  /// The app's version (`versionName`, `CFBundleShortVersionString`).
  final String appVersion;

  /// The build number (`versionCode`, `CFBundleVersion`). A change with the same version is an
  /// update too.
  final String appBuild;

  /// `android` or `ios`.
  final String platform;

  /// The SDK and its version, `flutter/0.1.0`.
  final String sdk;

  /// The framework's name (`flutter`), sent on every event. Empty when unknown.
  final String engine;

  /// The framework's version, sent on every event. Empty when unknown.
  final String engineVersion;

  /// True for debug and profile builds and emulators: queued events are sent every 2 seconds.
  /// Stays on the device.
  final bool debug;

  /// Whether uncaught errors become `error` events.
  final bool reportErrors;

  /// Packages whose frames count as the app's code although the default says otherwise.
  final Set<String> inAppIncludes;

  /// Packages whose frames are not the app's code (a vendored library).
  final Set<String> inAppExcludes;
}
