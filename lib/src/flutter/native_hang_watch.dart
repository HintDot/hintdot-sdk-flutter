import 'dart:async';

import 'package:flutter/services.dart';

import '../core/hang_mark.dart';
import '../core/hintdot_client.dart';
import '../core/host.dart';

/// The plugin's native freeze watch: Dart runs on the thread to be watched, so a native thread asks the app's main
/// thread for an answer twice a second. It only measures and keeps the mark of a frozen app ([HangMark]). What counts
/// as a freeze is [HintDotClient.freeze]'s to say.
final class NativeHangWatch {
  /// A watch over [_channel], the plugin's.
  NativeHangWatch(this._channel, this._log);

  final MethodChannel _channel;
  final HintDotLog _log;

  /// Hands every silence the watch reports to [client].
  void listen(HintDotClient client) {
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'freeze' || call.arguments is! Map) {
        return;
      }
      final silence = call.arguments as Map;
      int ms(String key) => silence[key] is int ? silence[key] as int : 0;
      try {
        client.freeze(DateTime.fromMillisecondsSinceEpoch(ms('since'), isUtc: true),
            Duration(milliseconds: ms('duration')), Duration(milliseconds: ms('gap')));
      } on Object catch (e) {
        _log.warn('The SDK failed to report a freeze: $e');
      }
    });
  }

  /// Starts the watch with the mark at [markPath], or stops it and deletes the mark.
  void run(bool on, String markPath) => unawaited(_run(on, markPath));

  Future<void> _run(bool on, String markPath) async {
    try {
      await _channel.invokeMethod<void>(on ? 'watch' : 'unwatch', {
        'mark': markPath,
        'report_from': HintDotClient.freezeFrom.inMilliseconds,
        'mark_from': HangMark.after.inMilliseconds,
      });
    } on Object catch (e) {
      _log.warn('The freeze watch did not ${on ? 'start' : 'stop'}: $e');
    }
  }

  /// Stops listening.
  void close() => _channel.setMethodCallHandler(null);
}
