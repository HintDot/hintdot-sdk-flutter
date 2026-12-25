import 'dart:convert';
import 'dart:io';

import 'hintdot_event.dart';
import 'host.dart';
import 'session_tracker.dart';

/// The user's answer to the developer's consent dialog.
enum HintDotConsent {
  /// Not asked yet, or not answered: full mode holds the events in memory until the answer.
  unknown,

  /// The user agreed.
  granted,

  /// The user refused or withdrew: full mode collects nothing, anonymous mode goes on as before.
  denied,
}

/// What the SDK keeps between launches in `state.json`.
final class SdkState {
  /// The user's consent answer. Stored even when it is "no", so the next launch stays anonymous.
  HintDotConsent consent = HintDotConsent.unknown;

  /// The install id, full mode after consent only.
  String? installId;

  /// The random id anonymous events carry instead of an install id (`anon_id`), so the server tells
  /// devices apart without their IP. Replaced at the start of each UTC week, deleted by a "yes" in
  /// full mode, a withdrawal and an opt-out. Null until the first anonymous event.
  String? anonId;

  /// The Monday (UTC, `yyyy-MM-dd`) of the week [anonId] was made for. Null with it.
  String? anonWeek;

  /// True once `first_launch` was queued for this install.
  bool firstLaunchSent = false;

  /// The app version of the last session. Null before the first one.
  String? version;

  /// The build number of the last session. Null before the first one.
  String? build;

  /// Sessions of this install id, counting the one consent was given in. 0 without an id.
  int sessionCount = 0;

  /// True while the user has opted out of all collection, the anonymous kind included. Stored, so
  /// later launches stay silent.
  bool optedOut = false;

  /// The app's data epoch as the server last named it (`data_epoch` in its answer, epoch milliseconds). Another one
  /// means the app's data was deleted there. Null before the first answer that names one.
  int? dataEpoch;

  /// The open session, or null when the last one ended properly.
  SessionSnapshot? session;
}

/// Reads and writes [SdkState] as `state.json`. A write goes to a temporary file that then
/// replaces the old one, so a kill mid-write leaves the previous state. Never throws.
final class StateStore {
  /// A store in [directory], created on the first save.
  StateStore(this._directory, this._log);

  final String _directory;
  final HintDotLog _log;

  String get _path => '$_directory${Platform.pathSeparator}state.json';

  /// The stored state. A fresh one when there is no file or it cannot be read.
  SdkState load() {
    final file = File(_path);
    if (!file.existsSync()) {
      return SdkState();
    }
    try {
      final json = jsonDecode(file.readAsStringSync());
      if (json is Map<String, Object?>) {
        return _fromJson(json);
      }
    } on FormatException {
      /* Falls through to the reset below. */
    } on FileSystemException catch (e) {
      _log.warn('Could not read the SDK state file: ${e.message}');
      return SdkState();
    }
    _log.warn('The SDK state file is unreadable and was reset.');
    return SdkState();
  }

  /// Writes [state]. An I/O error is logged.
  void save(SdkState state) {
    final temp = File('$_path.tmp');
    try {
      Directory(_directory).createSync(recursive: true);
      temp.writeAsStringSync(jsonEncode(_toJson(state)), flush: true);
      temp.renameSync(_path);
    } on FileSystemException catch (e) {
      _log.warn('Could not write the SDK state file: ${e.message}');
    }
  }

  static Map<String, Object?> _toJson(SdkState state) => {
        'consent': state.consent.name,
        'install_id': state.installId,
        'anon_id': state.anonId,
        'anon_week': state.anonWeek,
        'first_launch_sent': state.firstLaunchSent,
        'version': state.version,
        'build': state.build,
        'session_count': state.sessionCount,
        'opted_out': state.optedOut,
        if (state.dataEpoch case final epoch?) 'data_epoch': epoch,
        if (state.session case final session?)
          'session': {
            'id': session.id,
            'started_at': HintDotEvent.iso(session.startedAt),
            'last_activity': HintDotEvent.iso(session.lastActivity),
            'engaged_ms': session.engagedMs,
            'next_seq': session.nextSeq,
            if (session.processId != 0) 'pid': session.processId,
          },
      };

  static SdkState _fromJson(Map<String, Object?> json) {
    final state = SdkState()
      ..consent = HintDotConsent.values.firstWhere((c) => c.name == json['consent'], orElse: () => HintDotConsent.unknown)
      ..installId = _text(json['install_id'])
      ..anonId = _text(json['anon_id'])
      ..anonWeek = _text(json['anon_week'])
      ..firstLaunchSent = json['first_launch_sent'] == true
      ..version = _text(json['version'])
      ..build = _text(json['build'])
      ..sessionCount = _number(json['session_count'])
      ..optedOut = json['opted_out'] == true
      ..dataEpoch = json['data_epoch'] is int ? json['data_epoch'] as int : null;
    final session = json['session'];
    if (session is Map<String, Object?>) {
      final id = _text(session['id']);
      final started = _time(session['started_at']);
      final last = _time(session['last_activity']);
      if (id != null && started != null && last != null) {
        state.session = SessionSnapshot(
          id: id,
          startedAt: started,
          lastActivity: last,
          engagedMs: _number(session['engaged_ms']),
          nextSeq: _number(session['next_seq']),
          processId: _number(session['pid']),
        );
      }
    }
    return state;
  }

  static String? _text(Object? value) => value is String ? value : null;

  static int _number(Object? value) => value is num ? value.toInt() : 0;

  static DateTime? _time(Object? value) => value is String ? DateTime.tryParse(value)?.toUtc() : null;
}
