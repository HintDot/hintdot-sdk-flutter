import 'package:flutter/widgets.dart';

/// Reports the screen on top of a [Navigator] as `screen_view`:
/// add it to `MaterialApp.navigatorObservers`.
///
/// Only [PageRoute]s count: a dialog or a bottom sheet over a screen is not a new screen. The
/// screen is the route's `settings.name`, or what [nameExtractor] makes of the route. A route
/// without a name is skipped. The SDK sends a view only when the top screen's name changes, so
/// popping back to a screen is a view of it, and a rebuild or a replace by the same name is not.
class HintDotNavigatorObserver extends NavigatorObserver {
  /// An observer that reports through [onScreen].
  HintDotNavigatorObserver(this.onScreen, {this.nameExtractor});

  /// Called with the name of the screen now on top.
  final void Function(String name) onScreen;

  /// Names a route. Null skips it. Defaults to `route.settings.name`.
  final String? Function(Route<dynamic> route)? nameExtractor;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => _show(route);

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) => _show(newRoute);

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) => _show(previousRoute);

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) => _show(previousRoute);

  void _show(Route<dynamic>? route) {
    if (route is! PageRoute) {
      return;
    }
    final name = (nameExtractor ?? _settingsName)(route);
    if (name != null && name.trim().isNotEmpty) {
      onScreen(name);
    }
  }

  static String? _settingsName(Route<dynamic> route) => route.settings.name;
}
